//
//  PostAuthConfigView.swift
//  Enter Space
//
//  Created by Claude on 4/3/26.
//

import SwiftUI

/// The decisions the post-auth screen makes, kept free of SwiftUI state so
/// they can be tested directly.
enum PostAuthConfigLogic {
    /// Marker a token step puts in its config values; the screen swaps it for
    /// the exchanged token config before saving.
    static let pendingTokenKey = "_pending_login_token"

    /// Whether the Next / Done button is enabled for a step.
    static func canProceed(isOptional: Bool, inputType: StepInputType, hasSelection: Bool, textInput: String) -> Bool {
        if isOptional { return true }
        switch inputType {
        case .selection, .staticOptions:
            return hasSelection || !textInput.isEmpty
        case .textEntry, .tokenEntry:
            return !textInput.isEmpty
        }
    }

    /// The option to pick for the user right after a step's options load:
    /// the only option when there is exactly one, else the step default when
    /// it is among the options and nothing is chosen yet.
    static func autoSelection(options: [SelectionOption], existingSelection: String?, defaultId: String?) -> String? {
        if options.count == 1 { return options[0].id }
        if existingSelection == nil, let defaultId, options.contains(where: { $0.id == defaultId }) {
            return defaultId
        }
        return nil
    }

    /// Every step's config values merged for the final save. Steps whose
    /// single-use token was already exchanged are left out.
    static func combinedConfig(steps: [any PostAuthConfigStep], selections: [String: String],
                               exchangedStepIds: Set<String>) -> [String: Any] {
        var all: [String: Any] = [:]
        for step in steps {
            if exchangedStepIds.contains(step.stepId) { continue }
            guard let sel = selections[step.stepId] else { continue }
            for (key, value) in step.configValues(forSelection: sel) { all[key] = value }
        }
        return all
    }
}

/// A generic view that walks the user through post-auth configuration steps.
/// Replaces provider-specific views like OneDriveDriveSelectorView with a
/// reusable, data-driven flow.
struct PostAuthConfigView: View {
    let remoteName: String
    let flow: PostAuthConfigFlow
    let onComplete: () -> Void
    let onCancel: () -> Void

    @EnvironmentObject private var rcloneManager: RcloneManager
    @State private var currentStepIndex = 0
    @State private var selections: [String: String] = [:]  // stepId -> selected value
    @State private var options: [SelectionOption] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var textInput: String = ""
    @State private var isRetrying = false
    /// Token steps whose one-time login token was already exchanged (and saved)
    /// in `advanceToNextStep`. The final save must not exchange it again — the
    /// second exchange fails and used to abort the whole save, so later steps
    /// (e.g. Jottacloud's mountpoint) were silently dropped.
    @State private var exchangedTokenStepIds: Set<String> = []

    private var currentStep: (any PostAuthConfigStep)? {
        guard currentStepIndex < flow.steps.count else { return nil }
        return flow.steps[currentStepIndex]
    }

    private var isLastStep: Bool {
        currentStepIndex >= flow.steps.count - 1
    }

    private var totalSteps: Int {
        flow.steps.count
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Progress indicator
                if totalSteps > 1 {
                    progressBar
                        .padding(.horizontal)
                        .padding(.top, 8)
                }

                if isLoading {
                    loadingView
                } else if let error = errorMessage {
                    errorView(error)
                } else if let step = currentStep {
                    stepContentView(step)
                }
            }
            .navigationTitle(currentStep?.title ?? "Configure")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        onCancel()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if let step = currentStep {
                        if isLastStep {
                            Button("Done") {
                                saveAndComplete()
                            }
                            .disabled(!canProceed(step))
                        } else {
                            Button("Next") {
                                advanceToNextStep()
                            }
                            .disabled(!canProceed(step))
                        }
                    }
                }
            }
        }
        .onAppear {
            loadCurrentStep()
        }
        #if os(macOS)
        .frame(minWidth: 450, idealWidth: 500, minHeight: 400, idealHeight: 500)
        #endif
    }

    // MARK: - Progress Bar

    private var progressBar: some View {
        VStack(spacing: 4) {
            HStack {
                Text("Step \(currentStepIndex + 1) of \(totalSteps)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
            }
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.secondary.opacity(0.2))
                        .frame(height: 6)
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.accentColor)
                        .frame(width: geometry.size.width * CGFloat(currentStepIndex + 1) / CGFloat(totalSteps), height: 6)
                        .animation(.easeInOut, value: currentStepIndex)
                }
            }
            .frame(height: 6)
        }
        .padding(.bottom, 8)
    }

    // MARK: - Loading View

    private var loadingView: some View {
        VStack(spacing: 16) {
            Spacer()
            ProgressView()
                .scaleEffect(1.2)
            Text("Loading options...")
                .foregroundColor(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Error View

    private func errorView(_ error: String) -> some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
                .foregroundColor(.orange)
            Text("Error Loading Options")
                .font(.headline)
            Text(error)
                .font(.body)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)

            Button {
                isRetrying = true
                errorMessage = nil
                loadCurrentStep()
            } label: {
                HStack {
                    Image(systemName: "arrow.clockwise")
                    Text("Retry")
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(isRetrying)

            // Allow manual entry as fallback
            if let step = currentStep, !step.configKeys.isEmpty {
                VStack(spacing: 8) {
                    Divider()
                        .padding(.vertical)
                    Text("Or enter a value manually:")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    TextField("Enter \(step.configKeys.first ?? "value")", text: $textInput)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .padding(.horizontal)
                }
            }

            Spacer()
        }
    }

    // MARK: - Step Content

    private func stepContentView(_ step: any PostAuthConfigStep) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Step description
                Text(step.stepDescription)
                    .font(.body)
                    .foregroundColor(.secondary)
                    .padding(.horizontal)
                    .padding(.top, 8)

                switch step.inputType {
                case .selection, .staticOptions:
                    selectionListView(step)

                case .textEntry:
                    textEntryView(step)

                case .tokenEntry(let helpText, let linkURL, let linkTitle):
                    tokenEntryView(step, helpText: helpText, linkURL: linkURL, linkTitle: linkTitle)
                }
            }
        }
    }

    // MARK: - Selection List

    private func selectionListView(_ step: any PostAuthConfigStep) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if options.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "tray")
                        .font(.title2)
                        .foregroundColor(.secondary)
                    Text("No options available")
                        .font(.body)
                        .foregroundColor(.secondary)
                    if step.isOptional {
                        Text("You can skip this step to use the default value.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 40)
            } else {
                ForEach(options) { option in
                    Button {
                        selections[step.stepId] = option.id
                        textInput = option.id
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.title)
                                    .foregroundColor(.primary)
                                if let subtitle = option.subtitle {
                                    Text(subtitle)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                            Spacer()
                            if selections[step.stepId] == option.id {
                                Image(systemName: "checkmark")
                                    .foregroundColor(.accentColor)
                                    .fontWeight(.semibold)
                            }
                        }
                        .padding(.horizontal)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if option.id != options.last?.id {
                        Divider()
                            .padding(.leading)
                    }
                }
            }

            // Skip button for optional steps
            if step.isOptional {
                Divider()
                    .padding(.top, 8)
                Button {
                    skipStep(step)
                } label: {
                    HStack {
                        Image(systemName: "forward.fill")
                            .font(.caption)
                        Text("Skip (use default)")
                            .font(.body)
                    }
                    .foregroundColor(.accentColor)
                    .padding(.horizontal)
                    .padding(.vertical, 12)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Text Entry

    private func textEntryView(_ step: any PostAuthConfigStep) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Enter \(step.configKeys.first ?? "value")", text: $textInput)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif

            if let defaultVal = step.defaults.values.first, !defaultVal.isEmpty {
                Text("Default: \(defaultVal)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal)
    }

    // MARK: - Token Entry

    private func tokenEntryView(_ step: any PostAuthConfigStep, helpText: String, linkURL: URL?, linkTitle: String?) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            // Help text with prominent styling
            VStack(alignment: .leading, spacing: 8) {
                Label("Instructions", systemImage: "info.circle")
                    .font(.headline)

                Text(helpText)
                    .font(.body)
                    .foregroundColor(.secondary)
            }
            .padding()
            .background(Color.accentColor.opacity(0.08))
            .cornerRadius(12)

            // Link button to open the provider's settings page
            if let url = linkURL {
                Link(destination: url) {
                    HStack {
                        Image(systemName: "arrow.up.right.square")
                        Text(linkTitle ?? "Open in Browser")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }

            Divider()

            // Token input field
            VStack(alignment: .leading, spacing: 4) {
                Text("Paste your token below:")
                    .font(.subheadline)
                    .foregroundColor(.secondary)

                #if os(iOS)
                SecureField("Personal login token", text: $textInput)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                #else
                SecureField("Personal login token", text: $textInput)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                #endif
            }
        }
        .padding(.horizontal)
    }

    // MARK: - Actions

    private func canProceed(_ step: any PostAuthConfigStep) -> Bool {
        PostAuthConfigLogic.canProceed(
            isOptional: step.isOptional,
            inputType: step.inputType,
            hasSelection: selections[step.stepId] != nil,
            textInput: textInput
        )
    }

    private func skipStep(_ step: any PostAuthConfigStep) {
        // Apply defaults
        for (key, value) in step.defaults {
            selections[step.stepId] = value
            _ = key  // The stepId tracks which step provided this
        }
        advanceToNextStep()
    }

    private func advanceToNextStep() {
        guard let step = currentStep else { return }

        // Store the current selection
        let selectedValue = selections[step.stepId] ?? textInput
        if !selectedValue.isEmpty {
            selections[step.stepId] = selectedValue
        }

        // Save this step's config values immediately so dependent steps can read them
        let configVals = step.configValues(forSelection: selectedValue)

        // Special handling: Jottacloud token exchange
        if let pendingToken = configVals["_pending_login_token"] {
            isLoading = true
            Task {
                do {
                    let exchangedConfig = try await JottacloudTokenStep.exchangeToken(pendingToken)
                    try await rcloneManager.updateRemoteConfigDirect(name: remoteName, parameters: exchangedConfig)
                    await MainActor.run {
                        exchangedTokenStepIds.insert(step.stepId)
                        isLoading = false
                        textInput = ""
                        currentStepIndex += 1
                        loadCurrentStep()
                    }
                } catch {
                    await MainActor.run {
                        errorMessage = String(localized: "Token exchange failed: \(error.localizedDescription)")
                        isLoading = false
                    }
                }
            }
            return
        }

        guard !configVals.isEmpty else {
            textInput = ""
            currentStepIndex += 1
            loadCurrentStep()
            return
        }

        // Await the write before moving on: updateRemoteConfigDirect is a
        // read-modify-write of the whole config, so an unawaited save could
        // land after (and clobber) a later step's save.
        isLoading = true
        Task {
            do {
                try await rcloneManager.updateRemoteConfigDirect(name: remoteName, parameters: configVals)
                await MainActor.run {
                    textInput = ""
                    currentStepIndex += 1
                    loadCurrentStep()
                }
            } catch {
                await MainActor.run {
                    errorMessage = error.localizedDescription
                    isLoading = false
                }
            }
        }
    }

    private func loadCurrentStep() {
        guard let step = currentStep else {
            // All steps done
            saveAndComplete()
            return
        }

        isLoading = true
        errorMessage = nil
        options = []
        isRetrying = false

        Task {
            do {
                let loadedOptions = try await step.loadOptions(
                    remoteName: remoteName,
                    rcloneManager: rcloneManager,
                    previousSelections: selections
                )

                await MainActor.run {
                    options = loadedOptions
                    // Auto-select the only option, or pre-fill the default —
                    // never over a choice the user already made (a Retry
                    // reloads this step).
                    if let auto = PostAuthConfigLogic.autoSelection(
                        options: loadedOptions,
                        existingSelection: selections[step.stepId],
                        defaultId: step.defaults.values.first
                    ) {
                        selections[step.stepId] = auto
                        textInput = auto
                    }
                    isLoading = false
                }
            } catch {
                await MainActor.run {
                    errorMessage = error.localizedDescription
                    isLoading = false
                    isRetrying = false
                }
            }
        }
    }

    private func saveAndComplete() {
        guard let step = currentStep ?? flow.steps.last else {
            onComplete()
            return
        }

        // Collect final selection for current step
        let selectedValue = selections[step.stepId] ?? textInput
        if !selectedValue.isEmpty {
            selections[step.stepId] = selectedValue
        }

        isLoading = true
        errorMessage = nil
        Task {
            do {
                // Build combined config from all steps
                var allConfigValues = PostAuthConfigLogic.combinedConfig(
                    steps: flow.steps,
                    selections: selections,
                    exchangedStepIds: exchangedTokenStepIds
                )

                // Handle Jottacloud token exchange if pending
                if let pendingToken = allConfigValues["_pending_login_token"] as? String {
                    allConfigValues.removeValue(forKey: "_pending_login_token")
                    let exchangedConfig = try await JottacloudTokenStep.exchangeToken(pendingToken)
                    for (key, value) in exchangedConfig {
                        allConfigValues[key] = value
                    }
                }

                // Save all config values
                if !allConfigValues.isEmpty {
                    if flow.useDirectConfigUpdate {
                        try await rcloneManager.updateRemoteConfigDirect(name: remoteName, parameters: allConfigValues)
                    } else {
                        try await rcloneManager.updateRemoteConfig(name: remoteName, parameters: allConfigValues)
                    }
                }

                await MainActor.run {
                    onComplete()
                }
            } catch {
                // Surface it — completing anyway left a half-configured remote
                // (Jottacloud fell back to the Archive mountpoint) with no hint why.
                await MainActor.run {
                    errorMessage = String(localized: "Couldn't save settings: \(error.localizedDescription)")
                    isLoading = false
                }
            }
        }
    }
}
