//
//  TVRemoteFormView.swift
//  EnterSpaceTV
//
//  Shared add/edit remote form for tvOS. Renders fields from each rclone
//  provider's option list with Required / Optional / Advanced collapsible
//  sections, generous tvOS-appropriate padding, and an OAuth-not-supported
//  detour for browser-required backends.
//

import SwiftUI
import OSLog

private struct PathBrowseItem: Identifiable {
    let id = UUID()
    let remoteName: String
    let optionKey: String
}

private let tvFormLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "TVRemoteForm")

enum TVRemoteFormMode {
    case add
    case edit(remote: Remote)
}

struct TVRemoteFormView: View {
    let mode: TVRemoteFormMode
    /// Testability seam: open the Optional / Advanced sections on appear.
    /// Production never sets it.
    var startsExpanded = false
    /// Set by the free home: restricts what can be added.
    var freeLimits: TVFreeFormLimits? = nil
    @EnvironmentObject var rcloneManager: RcloneManager
    @Environment(\.dismiss) private var dismiss

    @State private var navPath: [String] = []
    @State private var remoteName: String = ""
    @State private var fieldValues: [String: String] = [:]
    @State private var isSaving = false
    @State private var errorMessage: String?
    @State private var showDeleteConfirm = false
    @State private var optionalExpanded: Bool = false
    @State private var advancedExpanded: Bool = false
    @State private var prepopulateStatus: String?
    @State private var dumpDiagnostic: String?
    @State private var pathBrowseItem: PathBrowseItem?
    @State private var showingRemotePicker = false
    @State private var remotePickerOptionKey: String?

    /// Provider prefixes that require an interactive OAuth flow in a web
    /// browser. tvOS doesn't have a browser, so we route the user to
    /// iPhone / Mac for these.
    static let oauthProviders: Set<String> = [
        "drive", "dropbox", "box", "onedrive", "pcloud", "jottacloud",
        "mailru", "premiumizeme", "putio", "yandex", "zoho",
        "amazonclouddrive", "googlephotos", "gphotos", "hidrive"
    ]

    var body: some View {
        NavigationStack(path: $navPath) {
            ZStack {
                Color(red: 0.04, green: 0.06, blue: 0.14)
                    .ignoresSafeArea()
                formContent
            }
            .navigationTitle(navigationTitle)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .navigationDestination(for: String.self) { providerKey in
                TVProviderFormDestination(
                    providerKey: providerKey,
                    rcloneManager: rcloneManager,
                    dismiss: dismiss,
                    freeLimits: freeLimits
                )
            }
            .sheet(item: $pathBrowseItem) { item in
                RemotePathSelector(
                    remote: item.remoteName,
                    initialPath: fieldValues[item.optionKey] ?? "",
                    isPresented: Binding(
                        get: { pathBrowseItem != nil },
                        set: { if !$0 { pathBrowseItem = nil } }
                    )
                ) { selectedPath in
                    fieldValues[item.optionKey] = TVRemoteFormLogic.valueAfterBrowsing(
                        key: item.optionKey, remote: item.remoteName, selectedPath: selectedPath)
                }
            }
            .sheet(isPresented: $showingRemotePicker) {
                tvRemotePickerSheet
            }
            .onAppear(perform: prepopulate)
            .onAppear {
                if startsExpanded {
                    optionalExpanded = true
                    advancedExpanded = true
                }
            }
        }
    }

    @ViewBuilder
    private var formContent: some View {
        switch mode {
        case .add:
            Form {
                providerListSection
            }
        case .edit:
            Form {
                editFormContent
                errorMessageCard
            }
        }
    }

    private var probeMode: String {
        switch mode {
        case .add: return "add"
        case .edit(let r): return "edit(\(r.name ?? "?"))"
        }
    }

    @ViewBuilder
    private var editFormContent: some View {
        switch mode {
        case .edit(let remote):
            editModeContent(for: remote)
        default:
            EmptyView()
        }
    }

    private var providerListSection: some View {
        Section("Choose a Provider") {
            ForEach(supportedProviders, id: \.name) { provider in
                NavigationLink(value: provider.typeKey) {
                    VStack(alignment: .leading) {
                        Text(provider.description)
                        Text(provider.typeKey)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var nameInputSection: some View {
        Section("Remote Name") {
            TextField("e.g. My Cloud", text: $remoteName)
        }
    }

    /// Renders Required as an always-expanded Section, and Optional /
    /// Advanced behind a manual collapsible header (DisclosureGroup is
    /// unavailable on tvOS). The header is a focusable Button that
    /// toggles a @State flag; rows render below it only when expanded.
    @ViewBuilder
    private func optionSectionViews(for provider: Provider) -> some View {
        let groups = optionGroups(of: provider)
        if !groups.required.isEmpty {
            Section("Required") {
                ForEach(Array(groups.required.enumerated()), id: \.offset) { _, option in
                    simpleFieldRow(option: option)
                }
            }
        }
        if !groups.optional.isEmpty {
            collapsibleSection(
                title: "Optional",
                count: groups.optional.count,
                isExpanded: $optionalExpanded,
                options: groups.optional
            )
        }
        if !groups.advanced.isEmpty {
            collapsibleSection(
                title: "Advanced",
                count: groups.advanced.count,
                isExpanded: $advancedExpanded,
                options: groups.advanced
            )
        }
    }

    /// tvOS-friendly collapsible section. A Button header toggles
    /// `isExpanded`; the field rows are siblings inside the same
    /// Section, conditionally rendered.
    @ViewBuilder
    private func collapsibleSection(
        title: String,
        count: Int,
        isExpanded: Binding<Bool>,
        options: [ProviderOptions]
    ) -> some View {
        Section {
            Button {
                isExpanded.wrappedValue.toggle()
            } label: {
                HStack {
                    Text(title)
                        .font(.headline)
                    Text("· \(count) fields")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: isExpanded.wrappedValue ? "chevron.down" : "chevron.right")
                        .foregroundStyle(.secondary)
                }
            }
            if isExpanded.wrappedValue {
                ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                    simpleFieldRow(option: option)
                }
            }
        }
    }

    /// Form-native field row. Keeps a single field per row, lets tvOS
    /// render whichever input control is appropriate. No custom cards,
    /// no ZStacks, no fancy backgrounds — just a label and a control.
    /// Path and remote-location fields get a Browse button.
    @ViewBuilder
    private func simpleFieldRow(option: ProviderOptions) -> some View {
        let key = fieldKey(for: option)
        let label = displayLabel(for: option)
        if option.type.lowercased() == "bool" {
            Toggle(label, isOn: Binding(
                get: { (fieldValues[key] ?? option.defaultStr).lowercased() == "true" },
                set: { fieldValues[key] = $0 ? "true" : "false" }
            ))
        } else if option.isPassword || option.sensitive {
            VStack(alignment: .leading) {
                Text(label).font(.caption).foregroundStyle(.secondary)
                SecureField(label, text: bindingFor(key: key, defaultValue: ""))
            }
        } else if isRemoteLocationField(option) {
            remoteLocationRow(option: option, key: key, label: label)
        } else if isPathField(option) {
            pathFieldRow(option: option, key: key, label: label)
        } else {
            VStack(alignment: .leading) {
                Text(label).font(.caption).foregroundStyle(.secondary)
                TextField(label, text: bindingFor(key: key, defaultValue: option.defaultStr))
            }
        }
    }

    // MARK: - Path & Remote-Location Field Detection

    private func isPathField(_ option: ProviderOptions) -> Bool {
        TVRemoteFormLogic.isPathField(option)
    }

    private func isRemoteLocationField(_ option: ProviderOptions) -> Bool {
        TVRemoteFormLogic.isRemoteLocationField(option)
    }

    @ViewBuilder
    private func pathFieldRow(option: ProviderOptions, key: String, label: String) -> some View {
        let currentValue = fieldValues[key] ?? option.defaultStr
        VStack(alignment: .leading) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            TextField(label, text: bindingFor(key: key, defaultValue: option.defaultStr))
        }
        Button {
            if case .edit(let remote) = mode, let name = remote.name {
                pathBrowseItem = PathBrowseItem(remoteName: name, optionKey: key)
            }
        } label: {
            HStack {
                Image(systemName: "folder")
                    .foregroundColor(.accentColor)
                Text("Browse Path")
                Spacer()
                if !currentValue.isEmpty {
                    Text(currentValue)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func remoteLocationRow(option: ProviderOptions, key: String, label: String) -> some View {
        let currentValue = fieldValues[key] ?? option.defaultStr
        let (selectedRemote, remotePath) = TVRemoteFormLogic.splitRemoteLocation(currentValue)

        Text(label).font(.caption).foregroundStyle(.secondary)

        Button {
            remotePickerOptionKey = key
            showingRemotePicker = true
        } label: {
            HStack {
                Image(systemName: "externaldrive")
                    .foregroundColor(.accentColor)
                Text("Remote")
                Spacer()
                Text(selectedRemote.isEmpty ? "Select…" : selectedRemote)
                    .foregroundStyle(selectedRemote.isEmpty ? .secondary : .primary)
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        Button {
            if !selectedRemote.isEmpty {
                pathBrowseItem = PathBrowseItem(remoteName: selectedRemote, optionKey: key)
            }
        } label: {
            HStack {
                Image(systemName: "folder")
                    .foregroundColor(.accentColor)
                Text("Path")
                Spacer()
                Text(TVRemoteFormLogic.remotePathPlaceholder(selectedRemote: selectedRemote, remotePath: remotePath))
                    .foregroundStyle(selectedRemote.isEmpty ? .secondary : .primary)
                    .lineLimit(1)
                if !selectedRemote.isEmpty {
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .disabled(selectedRemote.isEmpty)
    }

    @ViewBuilder
    private var tvRemotePickerSheet: some View {
        TVRemotePickerSheetContent(
            title: "Select Remote",
            remotes: selectableRemotes,
            onCancel: { showingRemotePicker = false },
            onSelect: { remote in
                if let key = remotePickerOptionKey, let name = remote.name {
                    fieldValues[key] = TVRemoteFormLogic.replacingRemote(in: fieldValues[key] ?? "", with: name)
                }
                showingRemotePicker = false
            }
        )
    }

    /// Remotes available for remote-location fields. Mirrors HomeView's
    /// behavior: hidden remotes are filtered unless the user has unlocked
    /// hidden remotes on this device.
    private var selectableRemotes: [Remote] {
        let hidden = SharedData.hiddenRemoteNames
        let tvHidden = FavoritesManager.shared.cachedTVHiddenRemotes
        let editingName: String?
        if case .edit(let editingRemote) = mode { editingName = editingRemote.name } else { editingName = nil }
        return TVRemoteFormLogic.selectableRemotes(
            rcloneManager.remotes,
            hiddenNames: hidden.union(tvHidden),
            hiddenUnlocked: TVHiddenRemotesUnlock.isUnlocked(deviceId: DeviceIdentifier.shared.id),
            excluding: editingName)
    }

    @ViewBuilder
    private func editModeContent(for remote: Remote) -> some View {
        if let provider = providerForRemote(remote) {
            Section("Editing \(remote.displayName)") {
                HStack { Text("Type:"); Text(remote.type).foregroundStyle(.secondary); Spacer() }
                if let status = prepopulateStatus {
                    Text(status).font(.caption).foregroundStyle(.secondary)
                }
            }
            if Self.oauthProviders.contains(provider.typeKey) {
                Section(remote.displayName) {
                    Label("OAuth — re-auth on iPhone/Mac", systemImage: "safari")
                    Text("This remote uses OAuth, which can only be re-authorized through a web browser.")
                        .foregroundStyle(.secondary)
                }
            } else {
                optionSectionViews(for: provider)
                Section {
                    Button {
                        save(provider: provider, editingRemote: remote)
                    } label: {
                        HStack {
                            if isSaving { ProgressView() }
                            Text("Save Changes")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .disabled(isSaving)
                }
            }
            Section {
                Button(role: .destructive) {
                    showDeleteConfirm = true
                } label: {
                    Text("Delete Remote").frame(maxWidth: .infinity)
                }
                .alert("Delete \(remote.displayName)?", isPresented: $showDeleteConfirm) {
                    Button("Cancel", role: .cancel) {}
                    Button("Delete", role: .destructive) { delete(remote: remote) }
                } message: {
                    Text("This removes the remote from rclone on every device synced via iCloud.")
                }
            }
        } else {
            Section("Provider not available") {
                Text("Provider definition for '\(remote.type)' isn't loaded. Edit this remote on your iPhone or Mac instead.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var errorMessageCard: some View {
        if let errorMessage {
            Section("Error") {
                Text(errorMessage).foregroundStyle(.red)
            }
        }
    }

    // MARK: - Diagnostic (only shown when prepopulate had a problem)

    /// Tiny status footer surfaced under the "Editing X" header when
    /// prepopulate succeeded — empty in the success case. Keeps the
    /// failure path debuggable on-device without a permanent yellow card.
    @ViewBuilder
    private var diagnosticCard: some View {
        EmptyView()
    }


    // MARK: - Helpers

    private var navigationTitle: String {
        switch mode {
        case .add: return "Add Remote"
        case .edit(let r): return "Edit \(r.displayName)"
        }
    }

    private var supportedProviders: [Provider] {
        let all = TVRemoteFormLogic.supportedProviders(rcloneManager.providers)
        guard let freeLimits else { return all }
        return all.filter { freeLimits.offers($0.typeKey) }
    }

    private func providerForRemote(_ remote: Remote) -> Provider? {
        rcloneManager.providers.first { $0.typeKey == remote.type }
    }

    /// Buckets a provider's options into required / optional / advanced
    /// while filtering out config-hidden internal fields (OAuth tokens).
    /// `Hide` is a bitfield in rclone (fs/option.go, OptionVisibility):
    ///   bit 0 (value 1) = OptionHideCommandLine — hide from CLI flags
    ///   bit 1 (value 2) = OptionHideConfigurator — hide from interactive
    ///                                              config UI
    /// We must keep CommandLine-hidden options visible (those are still
    /// user-facing in the config flow — e.g. SFTP `host`, `user`, etc.
    /// are typically tagged hide=1 to keep them out of `rclone --flags`
    /// help, but they're absolutely required in the configurator).
    /// Only skip when the Configurator bit is set.
    private func optionGroups(of provider: Provider) -> TVRemoteFormLogic.OptionGroups {
        TVRemoteFormLogic.optionGroups(of: provider.options)
    }

    private func displayLabel(for option: ProviderOptions) -> String {
        TVRemoteFormLogic.displayLabel(for: option)
    }

    /// Stable map key for an option. Uses rclone's canonical `Name` first
    /// (which is what `config/dump` and the on-disk rclone.conf use as the
    /// key — e.g. "host", "user", "port"). Falls back to `fieldName` only
    /// when Name is missing, then to a hash of the help string so two
    /// distinct options never collide under an empty key.
    ///
    /// Getting this order right is what makes the Edit form pre-populate
    /// correctly — config/dump emits lowercase Name keys, so prepopulate's
    /// `fieldValues[key] = remoteDict[key]` only sticks when our binding
    /// key matches.
    private func fieldKey(for option: ProviderOptions) -> String {
        TVRemoteFormLogic.fieldKey(for: option)
    }

    private func bindingFor(key: String, defaultValue: String) -> Binding<String> {
        Binding(
            get: { fieldValues[key] ?? defaultValue },
            set: { fieldValues[key] = $0 }
        )
    }

    // MARK: - Actions

    private func prepopulate() {
        guard case .edit(let remote) = mode, let name = remote.name else { return }
        Task {
            await loadValues(forRemoteName: name, attempt: 0)
        }
    }

    /// Pull the remote's current values from rclone's live config and
    /// stuff them into `fieldValues`. Retries up to 3 times with a small
    /// delay because the RC server can take a moment to answer if the
    /// form opens during the cold-start window. Falls back to the
    /// directly-decoded /config/dump body via Alamofire if the
    /// completion-based path errors out — the latter has a tight
    /// semaphore and tends to fail under heavy sync load.
    @MainActor
    private func loadValues(forRemoteName name: String, attempt: Int) async {
        prepopulateStatus = attempt == 0
            ? "Loading current values…"
            : "Loading current values… (retry \(attempt + 1)/3)"

        // Hit config/dump directly through the cert-trusting URLSession.
        // The String-based Rclone.request() goes through plain Alamofire
        // which doesn't trust the RC server's self-signed cert, so HTTPS
        // calls there fail with NSFileProviderError -1002 even though the
        // server is fine. Bypass that by building the request manually
        // against the same session loadRemotes() uses successfully.
        //
        // IMPORTANT: send an empty JSON object `{}` as the body, not no
        // body. rclone's RC handler rejects POST requests that declare
        // `Content-Type: application/json` with an empty payload — it
        // returns a 400-ish error JSON `{error, input, path, status}`
        // which we mistook for a missing-remote case. The successful
        // loadRemotes path uses Rclone.request with jsonData: nil which
        // never sets Content-Type, dodging the same trap.
        let (data, requestError): (Data?, Error?) = await {
            let rclone = Rclone.getInstance()
            let baseUrl = await rclone.getRcUrl()
            let url = baseUrl.appendingPathComponent("config/dump")
            let password = rclone.sharedPassword
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 15
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
            // Empty JSON object body — rclone needs SOMETHING parseable
            // when Content-Type advertises JSON.
            request.httpBody = "{}".data(using: .utf8)
            if !password.isEmpty {
                let loginString = "\(defaultUser):\(password)"
                if let loginData = loginString.data(using: .utf8) {
                    request.setValue("Basic \(loginData.base64EncodedString())", forHTTPHeaderField: "Authorization")
                }
            }
            do {
                let (data, _) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)
                return (data, nil)
            } catch {
                return (nil, error)
            }
        }()

        guard let data,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            if attempt < 2 {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                await loadValues(forRemoteName: name, attempt: attempt + 1)
                return
            }
            let detail = requestError?.localizedDescription
                ?? (data == nil ? "no response from rclone RC server" : "response wasn't valid JSON")
            // Surface the actual response body when JSON parsing failed
            // so we can see if it was an error message or an unexpected
            // shape (HTTP 401 page, etc).
            if let d = data, let s = String(data: d, encoding: .utf8) {
                dumpDiagnostic = "HTTP \(d.count)B body: \(s.prefix(200))"
            }
            prepopulateStatus = "Couldn't load current values: \(detail) — fields show provider defaults."
            tvFormLogger.error("⚠️ prepopulate: config/dump failed after 3 attempts: \(LogRedaction.text(detail), privacy: .public)")
            return
        }
        // We have JSON — capture the top-level shape so a "not found"
        // outcome is debuggable on-device.
        let keys = root.keys.sorted()
        dumpDiagnostic = TVRemoteFormLogic.dumpDiagnostic(keys: keys)

        // Detect rclone's RC error envelope ({error, input, path, status})
        // and surface its message instead of the generic "not found".
        if let errMsg = TVRemoteFormLogic.rcErrorMessage(in: root) {
            if attempt < 2 {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                await loadValues(forRemoteName: name, attempt: attempt + 1)
                return
            }
            prepopulateStatus = "rclone rejected config/dump: \(errMsg) — fields show provider defaults."
            tvFormLogger.error("⚠️ prepopulate: rclone error response: \(LogRedaction.text(errMsg), privacy: .public)")
            return
        }

        // Try exact match first, then case-insensitive.
        guard let remoteDict = TVRemoteFormLogic.remoteDict(in: root, named: name) else {
            prepopulateStatus = "Remote '\(name)' not found in rclone config — fields show provider defaults. (Sync from iCloud and try again.)"
            tvFormLogger.error("⚠️ prepopulate: '\(LogRedaction.name(name), privacy: .public)' missing from config/dump (have: \(LogRedaction.text(root.keys.sorted().joined(separator: ", ")), privacy: .public))")
            return
        }

        let normalized = TVRemoteFormLogic.normalizedValues(remoteDict)
        tvFormLogger.notice("✅ prepopulate: loaded \(LogRedaction.text(normalized.count), privacy: .public) fields for \(LogRedaction.name(name), privacy: .public): \(LogRedaction.text(normalized.keys.sorted().joined(separator: ", ")), privacy: .public)")
        for (key, value) in normalized {
            fieldValues[key] = value
        }
        prepopulateStatus = nil
    }

    private func save(provider: Provider, editingRemote: Remote?) {
        isSaving = true
        errorMessage = nil

        let trimmedName = (editingRemote?.name ?? remoteName).trimmingCharacters(in: .whitespaces)
        let params = TVRemoteFormLogic.saveParameters(from: fieldValues)

        Task {
            do {
                try await rcloneManager.createRemoteDirect(
                    name: trimmedName, type: provider.typeKey, parameters: params
                )
                await MainActor.run {
                    isSaving = false
                    dismiss()
                }
            } catch {
                await MainActor.run {
                    isSaving = false
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func delete(remote: Remote) {
        isSaving = true
        rcloneManager.deleteRemote(remote) { err in
            Task { @MainActor in
                isSaving = false
                if let err {
                    errorMessage = err.localizedDescription
                } else {
                    dismiss()
                }
            }
        }
    }
}

// MARK: - Pushed destination for Add Remote flow

/// Standalone form shown after selecting a provider in the Add Remote
/// picker. Using a NavigationStack destination (push) instead of
/// swapping Form content in-place avoids the tvOS SwiftUI bug where
/// Form fails to re-render when its @ViewBuilder conditional branch
/// changes.
struct TVProviderFormDestination: View {
    let providerKey: String
    let rcloneManager: RcloneManager
    let dismiss: DismissAction
    /// Testability seam: open the Optional / Advanced sections on appear.
    var startsExpanded = false
    var freeLimits: TVFreeFormLimits? = nil

    @State private var remoteName: String = ""
    @State private var fieldValues: [String: String] = [:]
    @State private var isSaving = false
    @State private var errorMessage: String?
    @State private var optionalExpanded: Bool = false
    @State private var advancedExpanded: Bool = false
    @State private var pathBrowseItem: PathBrowseItem?
    @State private var showingRemotePicker = false
    @State private var remotePickerOptionKey: String?

    private static let oauthProviders: Set<String> = TVRemoteFormView.oauthProviders

    private var provider: Provider? {
        rcloneManager.providers.first { $0.typeKey == providerKey }
            ?? rcloneManager.providers.first { $0.name == providerKey }
    }

    var body: some View {
        ZStack {
            Color(red: 0.04, green: 0.06, blue: 0.14)
                .ignoresSafeArea()
            Form {
                content
                if let errorMessage {
                    Section("Error") {
                        Text(errorMessage).foregroundStyle(.red)
                    }
                }
            }
        }
        .navigationTitle("Add Remote")
        .onAppear {
            if startsExpanded {
                optionalExpanded = true
                advancedExpanded = true
            }
            if let name = freeLimits?.requiredName, remoteName.isEmpty {
                remoteName = name
            }
        }
        .sheet(item: $pathBrowseItem) { item in
            RemotePathSelector(
                remote: item.remoteName,
                initialPath: fieldValues[item.optionKey] ?? "",
                isPresented: Binding(
                    get: { pathBrowseItem != nil },
                    set: { if !$0 { pathBrowseItem = nil } }
                )
            ) { selectedPath in
                fieldValues[item.optionKey] = TVRemoteFormLogic.valueAfterBrowsing(
                    key: item.optionKey, remote: item.remoteName, selectedPath: selectedPath)
            }
        }
        .sheet(isPresented: $showingRemotePicker) {
            addRemotePickerSheet
        }
    }

    @ViewBuilder
    private var addRemotePickerSheet: some View {
        TVRemotePickerSheetContent(
            title: "Select Remote",
            remotes: selectableRemotes,
            onCancel: { showingRemotePicker = false },
            onSelect: { remote in
                if let key = remotePickerOptionKey, let name = remote.name {
                    fieldValues[key] = TVRemoteFormLogic.replacingRemote(in: fieldValues[key] ?? "", with: name)
                }
                showingRemotePicker = false
            }
        )
    }

    private var selectableRemotes: [Remote] {
        let hidden = SharedData.hiddenRemoteNames
        let tvHidden = FavoritesManager.shared.cachedTVHiddenRemotes
        let all = TVRemoteFormLogic.selectableRemotes(
            rcloneManager.remotes,
            hiddenNames: hidden.union(tvHidden),
            hiddenUnlocked: TVHiddenRemotesUnlock.isUnlocked(deviceId: DeviceIdentifier.shared.id))
        guard let freeLimits else { return all }
        return all.filter { freeLimits.pickableNames.contains($0.name ?? "") }
    }

    @ViewBuilder
    private var content: some View {
        if let provider {
            if Self.oauthProviders.contains(provider.typeKey) {
                Section(provider.description) {
                    Label("Browser sign-in required", systemImage: "safari")
                    Text("\(provider.description) requires signing in through a web browser, which Apple TV doesn't have. Set this remote up in Enter Space on your iPhone or Mac — it'll sync here automatically.")
                        .foregroundStyle(.secondary)
                }
            } else {
                Section("Remote Name") {
                    TextField("e.g. My Cloud", text: $remoteName)
                }
                optionSectionViews(for: provider)
                Section {
                    Button {
                        save(provider: provider)
                    } label: {
                        HStack {
                            if isSaving { ProgressView() }
                            Text("Add Remote")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .disabled(isSaving || remoteName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        } else {
            Section("Provider not loaded") {
                Text("Couldn't find a loaded definition for '\(providerKey)'. You can still create a minimal remote — settings can be added later on iPhone/Mac.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Section("Remote Name") {
                TextField("e.g. My Cloud", text: $remoteName)
            }
            Section {
                Button {
                    saveFallback()
                } label: {
                    Text("Add Remote").frame(maxWidth: .infinity)
                }
                .disabled(isSaving || remoteName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    // MARK: - Option sections

    @ViewBuilder
    private func optionSectionViews(for provider: Provider) -> some View {
        let groups = optionGroups(of: provider)
        if !groups.required.isEmpty {
            Section("Required") {
                ForEach(Array(groups.required.enumerated()), id: \.offset) { _, option in
                    fieldRow(option: option)
                }
            }
        }
        if !groups.optional.isEmpty {
            Section {
                Button {
                    optionalExpanded.toggle()
                } label: {
                    HStack {
                        Text("Optional").font(.headline)
                        Text("· \(groups.optional.count) fields").font(.subheadline).foregroundStyle(.secondary)
                        Spacer()
                        Image(systemName: optionalExpanded ? "chevron.down" : "chevron.right").foregroundStyle(.secondary)
                    }
                }
                if optionalExpanded {
                    ForEach(Array(groups.optional.enumerated()), id: \.offset) { _, option in
                        fieldRow(option: option)
                    }
                }
            }
        }
        if !groups.advanced.isEmpty {
            let advancedOnly = groups.required.isEmpty && groups.optional.isEmpty
            Section {
                Button {
                    advancedExpanded.toggle()
                } label: {
                    HStack {
                        Text("Advanced").font(.headline)
                        Text("· \(groups.advanced.count) fields").font(.subheadline).foregroundStyle(.secondary)
                        Spacer()
                        Image(systemName: (advancedExpanded || advancedOnly) ? "chevron.down" : "chevron.right").foregroundStyle(.secondary)
                    }
                }
                if advancedExpanded || advancedOnly {
                    ForEach(Array(groups.advanced.enumerated()), id: \.offset) { _, option in
                        fieldRow(option: option)
                    }
                }
            }
        }
    }

    private func optionGroups(of provider: Provider) -> TVRemoteFormLogic.OptionGroups {
        TVRemoteFormLogic.optionGroups(of: provider.options)
    }

    private func isPathField(_ option: ProviderOptions) -> Bool {
        TVRemoteFormLogic.isPathField(option)
    }

    private func isRemoteLocationField(_ option: ProviderOptions) -> Bool {
        TVRemoteFormLogic.isRemoteLocationField(option)
    }

    @ViewBuilder
    private func fieldRow(option: ProviderOptions) -> some View {
        let key = TVRemoteFormLogic.fieldKey(for: option)
        let label = TVRemoteFormLogic.displayLabel(for: option)
        if option.type.lowercased() == "bool" {
            Toggle(label, isOn: Binding(
                get: { (fieldValues[key] ?? option.defaultStr).lowercased() == "true" },
                set: { fieldValues[key] = $0 ? "true" : "false" }
            ))
        } else if option.isPassword || option.sensitive {
            VStack(alignment: .leading) {
                Text(label).font(.caption).foregroundStyle(.secondary)
                SecureField(label, text: bindingFor(key: key, defaultValue: ""))
            }
        } else if isRemoteLocationField(option) {
            let currentValue = fieldValues[key] ?? option.defaultStr
            let (selectedRemote, remotePath) = TVRemoteFormLogic.splitRemoteLocation(currentValue)

            Text(label).font(.caption).foregroundStyle(.secondary)

            Button {
                remotePickerOptionKey = key
                showingRemotePicker = true
            } label: {
                HStack {
                    Image(systemName: "externaldrive")
                        .foregroundColor(.accentColor)
                    Text("Remote")
                    Spacer()
                    Text(selectedRemote.isEmpty ? "Select…" : selectedRemote)
                        .foregroundStyle(selectedRemote.isEmpty ? .secondary : .primary)
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Button {
                if !selectedRemote.isEmpty {
                    pathBrowseItem = PathBrowseItem(remoteName: selectedRemote, optionKey: key)
                }
            } label: {
                HStack {
                    Image(systemName: "folder")
                        .foregroundColor(.accentColor)
                    Text("Path")
                    Spacer()
                    Text(TVRemoteFormLogic.remotePathPlaceholder(selectedRemote: selectedRemote, remotePath: remotePath))
                        .foregroundStyle(selectedRemote.isEmpty ? .secondary : .primary)
                        .lineLimit(1)
                    if !selectedRemote.isEmpty {
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .disabled(selectedRemote.isEmpty)
        } else if isPathField(option) {
            let currentValue = fieldValues[key] ?? option.defaultStr
            VStack(alignment: .leading) {
                Text(label).font(.caption).foregroundStyle(.secondary)
                TextField(label, text: bindingFor(key: key, defaultValue: option.defaultStr))
            }
            if freeLimits == nil, !remoteName.trimmingCharacters(in: .whitespaces).isEmpty {
                Button {
                    let name = remoteName.trimmingCharacters(in: .whitespaces)
                    pathBrowseItem = PathBrowseItem(remoteName: name, optionKey: key)
                } label: {
                    HStack {
                        Image(systemName: "folder")
                            .foregroundColor(.accentColor)
                        Text("Browse Path")
                        Spacer()
                        if !currentValue.isEmpty {
                            Text(currentValue)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } else {
            VStack(alignment: .leading) {
                Text(label).font(.caption).foregroundStyle(.secondary)
                TextField(label, text: bindingFor(key: key, defaultValue: option.defaultStr))
            }
        }
    }

    private func bindingFor(key: String, defaultValue: String) -> Binding<String> {
        Binding(
            get: { fieldValues[key] ?? defaultValue },
            set: { fieldValues[key] = $0 }
        )
    }

    // MARK: - Save

    /// On the free home, refuse a name that is taken or could be read as a
    /// path, and a layer with no storage chosen.
    private func refusesSave(_ name: String, target: String?) -> Bool {
        guard let freeLimits else { return false }
        var limits = freeLimits
        limits.reservedNames.formUnion(rcloneManager.remotes.compactMap(\.name))
        errorMessage = limits.nameProblem(name) ?? limits.targetProblem(target)
        return errorMessage != nil
    }

    private func save(provider: Provider) {
        errorMessage = nil
        let trimmedName = remoteName.trimmingCharacters(in: .whitespaces)
        if refusesSave(trimmedName, target: fieldValues["remote"]) { return }
        isSaving = true
        let entered = TVRemoteFormLogic.saveParameters(from: fieldValues)
        Task {
            do {
                var params = entered
                // rclone reads password options in its obscured form.
                do {
                    for option in provider.options ?? [] where option.isPassword {
                        let key = TVRemoteFormLogic.fieldKey(for: option)
                        if let clear = params[key] as? String {
                            params[key] = try await rcloneManager.obscureString(clear)
                        }
                    }
                }
                try await rcloneManager.createRemoteDirect(
                    name: trimmedName, type: provider.typeKey, parameters: params
                )
                await MainActor.run { isSaving = false; dismiss() }
            } catch {
                await MainActor.run { isSaving = false; errorMessage = error.localizedDescription }
            }
        }
    }

    private func saveFallback() {
        errorMessage = nil
        let trimmedName = remoteName.trimmingCharacters(in: .whitespaces)
        // No fields here, so a layer can never have its storage.
        if refusesSave(trimmedName, target: nil) || freeLimits?.offers(providerKey) == false { return }
        isSaving = true
        Task {
            do {
                try await rcloneManager.createRemoteDirect(
                    name: trimmedName, type: providerKey, parameters: [:]
                )
                await MainActor.run { isSaving = false; dismiss() }
            } catch {
                await MainActor.run { isSaving = false; errorMessage = error.localizedDescription }
            }
        }
    }
}

/// Shared remote picker sheet content for tvOS. The `List` MUST be the
/// root view — wrapping it in a `VStack` with a header above it (which
/// looks nice in a mockup) silently collapses the List to zero height
/// in every sheet I've tested on tvOS 17/18, leaving the user staring
/// at just the title with no rows. Title + cancel go inside the List as
/// section content so they participate in the focus engine alongside
/// the remote rows.
struct TVRemotePickerSheetContent: View {
    let title: String
    let remotes: [Remote]
    let onCancel: () -> Void
    let onSelect: (Remote) -> Void

    var body: some View {
        List {
            // Cancel as the first row instead of a free-floating header
            // button. tvOS sheets have no chrome (no navigation bar
            // toolbar that actually renders), so the cancel affordance
            // has to live in the focusable list.
            //
            // Icon color choices:
            //   • Cancel uses `.secondary` (gray) — when this row is
            //     focused tvOS slams a near-white background underneath
            //     it, and a `.red` xmark goes pink/orange in that state.
            //     Secondary gray reads as "muted action" against both
            //     the dark unfocused and bright focused backgrounds.
            //   • Shape (xmark.circle.fill + "Cancel" label) carries the
            //     destructive intent without needing a loud color.
            Section {
                Button {
                    onCancel()
                } label: {
                    HStack {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                        Text("Cancel")
                        Spacer()
                    }
                }
            } header: {
                // Top padding pushes the title away from the sheet's
                // rounded-corner edge — without it the bold title sits
                // ~6pt from the corner and looks cramped on a 4K TV.
                Text(title)
                    .font(.title3)
                    .bold()
                    .foregroundStyle(.primary)
                    .textCase(nil)
                    .padding(.top, 40)
                    .padding(.bottom, 12)
            }

            if remotes.isEmpty {
                Section {
                    HStack {
                        Spacer()
                        VStack(spacing: 12) {
                            Image(systemName: "externaldrive.badge.questionmark")
                                .font(.system(size: 40))
                                .foregroundStyle(.secondary)
                            Text("No remotes available")
                                .font(.headline)
                            Text("Set up a remote in Enter Space on your iPhone or Mac first.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 20)
                }
            } else {
                Section("Remotes") {
                    ForEach(remotes, id: \.name) { remote in
                        Button {
                            onSelect(remote)
                        } label: {
                            HStack(spacing: 20) {
                                // useOriginalColors: false → template
                                // render with the accent color tint.
                                // Original SVG colors (e.g. Backblaze's
                                // black logomark) read as flat black on
                                // tvOS which clashes with the design.
                                TVProviderIconView(
                                    providerType: remote.type,
                                    size: 40,
                                    useOriginalColors: false
                                )
                                .frame(width: 50, height: 50)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(DeviceIdentifier.shared.removePrefix(from: remote.name ?? "") ?? remote.displayName)
                                        .font(.body)
                                    Text(remote.type)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            }
        }
        // Three modifiers conspire to keep the focus highlight inside
        // the sheet's rounded corners *without* clipping its rounded ends:
        //
        //   1. `.scrollClipDisabled()` turns off the scroll view's
        //      default clip mask. Without this, anything that renders
        //      beyond the List's bounds — including the system
        //      focus-lift highlight that extends ~10pt outside the row
        //      on each side — gets chopped at the List edge.
        //
        //   2. `.padding(.horizontal, 30)` actually narrows the List's
        //      frame by 60pt total. Rows inside inherit that narrower
        //      width, so the row-width focus highlight is also narrower
        //      and fits within the sheet's rounded corners. (Plain
        //      padding wouldn't be enough on its own because it
        //      imposes its own clip — that's what #1 solves.)
        //
        //   3. (Implicit) the row's content uses standard list-row
        //      insets, so the focus highlight has its normal lift
        //      overflow visible in the 30pt margin we just created.
        //
        // `.contentMargins` doesn't work for this — it indents the
        // visible content but leaves rows at full natural width, so
        // the highlight stays at sheet width and gets clipped by the
        // sheet's corner mask after the first layout pass.
        .scrollClipDisabled()
        .padding(.horizontal, 30)
    }
}
