//
//  InputComponents.swift
//  EnterSpaceShared
//
//  Unified, reusable input components for consistent styling across the app.
//  All text inputs, secure fields, and specialized inputs should use these components.
//

import SwiftUI

// MARK: - Standard Text Field

/// A styled text field that applies the app's consistent CapsuleInputStyle.
/// Use this for ALL text inputs throughout the app to ensure consistent styling.
public struct StandardTextField: View {
    let placeholder: String
    @Binding var text: String
    var keyboardType: KeyboardType = .default
    var autocorrection: Bool = true
    var autocapitalization: TextAutocapitalization = .sentences
    var submitLabel: SubmitLabel = .done
    var onSubmit: (() -> Void)?

    public enum KeyboardType {
        case `default`
        case email
        case url
        case number
        case decimal
        case phone

        #if os(iOS)
        var uiKeyboardType: UIKeyboardType {
            switch self {
            case .default: return .default
            case .email: return .emailAddress
            case .url: return .URL
            case .number: return .numberPad
            case .decimal: return .decimalPad
            case .phone: return .phonePad
            }
        }
        #endif
    }

    public enum TextAutocapitalization {
        case never
        case words
        case sentences
        case characters

        #if os(iOS)
        var textInputAutocapitalization: SwiftUI.TextInputAutocapitalization {
            switch self {
            case .never: return .never
            case .words: return .words
            case .sentences: return .sentences
            case .characters: return .characters
            }
        }
        #endif
    }

    public enum SubmitLabel {
        case done
        case go
        case send
        case search
        case next
        case `continue`
        case `return`

        var swiftUISubmitLabel: SwiftUI.SubmitLabel {
            switch self {
            case .done: return .done
            case .go: return .go
            case .send: return .send
            case .search: return .search
            case .next: return .next
            case .continue: return .continue
            case .return: return .return
            }
        }
    }

    public init(
        _ placeholder: String,
        text: Binding<String>,
        keyboardType: KeyboardType = .default,
        autocorrection: Bool = true,
        autocapitalization: TextAutocapitalization = .sentences,
        submitLabel: SubmitLabel = .done,
        onSubmit: (() -> Void)? = nil
    ) {
        self.placeholder = placeholder
        self._text = text
        self.keyboardType = keyboardType
        self.autocorrection = autocorrection
        self.autocapitalization = autocapitalization
        self.submitLabel = submitLabel
        self.onSubmit = onSubmit
    }

    public var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(CapsuleInputStyle())
            .autocorrectionDisabled(!autocorrection)
            .submitLabel(submitLabel.swiftUISubmitLabel)
            #if os(iOS)
            .keyboardType(keyboardType.uiKeyboardType)
            .textInputAutocapitalization(autocapitalization.textInputAutocapitalization)
            #endif
            .onSubmit {
                onSubmit?()
            }
    }
}

// MARK: - Secure Input Field

/// A secure text field with optional visibility toggle.
/// Use this for ALL password, secret, token, and other sensitive inputs.
public struct SecureInputField: View {
    let placeholder: String
    @Binding var text: String
    var showToggle: Bool = true
    var submitLabel: StandardTextField.SubmitLabel = .done
    var onSubmit: (() -> Void)?

    @State private var isVisible: Bool = false

    public init(
        _ placeholder: String,
        text: Binding<String>,
        showToggle: Bool = true,
        submitLabel: StandardTextField.SubmitLabel = .done,
        onSubmit: (() -> Void)? = nil
    ) {
        self.placeholder = placeholder
        self._text = text
        self.showToggle = showToggle
        self.submitLabel = submitLabel
        self.onSubmit = onSubmit
    }

    public var body: some View {
        HStack(spacing: 4) {
            Group {
                if isVisible {
                    TextField(placeholder, text: $text)
                        .submitLabel(submitLabel.swiftUISubmitLabel)
                        .onSubmit { onSubmit?() }
                } else {
                    SecureField(placeholder, text: $text)
                        .submitLabel(submitLabel.swiftUISubmitLabel)
                        .onSubmit { onSubmit?() }
                }
            }
            .textFieldStyle(CapsuleInputStyle())
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif

            if showToggle {
                Button {
                    isVisible.toggle()
                } label: {
                    Image(systemName: isVisible ? "eye.slash" : "eye")
                        .font(.body)
                        .foregroundColor(.primary)
                        .padding(12)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular, in: .circle)
                .help(isVisible ? "Hide value" : "Show value")
            }
        }
    }
}

// MARK: - Labeled Text Field

/// A text field with a label on the leading side.
/// Use for forms where the label and input are on the same row.
public struct LabeledTextField: View {
    let label: String
    let placeholder: String
    @Binding var text: String
    var keyboardType: StandardTextField.KeyboardType = .default

    public init(
        _ label: String,
        placeholder: String = "",
        text: Binding<String>,
        keyboardType: StandardTextField.KeyboardType = .default
    ) {
        self.label = label
        self.placeholder = placeholder
        self._text = text
        self.keyboardType = keyboardType
    }

    public var body: some View {
        HStack {
            Text(label)
            StandardTextField(placeholder, text: $text, keyboardType: keyboardType)
        }
    }
}

// MARK: - Labeled Secure Field

/// A secure field with a label on the leading side.
/// Use for forms where the label and input are on the same row.
public struct LabeledSecureField: View {
    let label: String
    let placeholder: String
    @Binding var text: String
    var showToggle: Bool = true

    public init(
        _ label: String,
        placeholder: String = "",
        text: Binding<String>,
        showToggle: Bool = true
    ) {
        self.label = label
        self.placeholder = placeholder
        self._text = text
        self.showToggle = showToggle
    }

    public var body: some View {
        HStack {
            Text(label)
            SecureInputField(placeholder, text: $text, showToggle: showToggle)
        }
    }
}

// MARK: - Numeric Input Field

/// A text field optimized for numeric input with optional bounds and formatting.
public struct NumericInputField: View {
    let placeholder: String
    @Binding var value: Double?
    var decimalPlaces: Int = 0
    var minimum: Double? = nil
    var maximum: Double? = nil

    @State private var textValue: String = ""

    public init(
        _ placeholder: String,
        value: Binding<Double?>,
        decimalPlaces: Int = 0,
        minimum: Double? = nil,
        maximum: Double? = nil
    ) {
        self.placeholder = placeholder
        self._value = value
        self.decimalPlaces = decimalPlaces
        self.minimum = minimum
        self.maximum = maximum
    }

    public var body: some View {
        TextField(placeholder, text: $textValue)
            .textFieldStyle(CapsuleInputStyle())
            #if os(iOS)
            .keyboardType(decimalPlaces > 0 ? .decimalPad : .numberPad)
            #endif
            .onChange(of: textValue) { _, newValue in
                updateValue(from: newValue)
            }
            .onAppear {
                if let v = value {
                    if decimalPlaces == 0 {
                        textValue = String(Int(v))
                    } else {
                        textValue = String(format: "%.\(decimalPlaces)f", v)
                    }
                }
            }
    }

    private func updateValue(from text: String) {
        guard !text.isEmpty else {
            value = nil
            return
        }

        if var num = Double(text) {
            if let min = minimum { num = max(min, num) }
            if let max = maximum { num = min(max, num) }
            value = num
        }
    }
}

// MARK: - Preview

#if DEBUG
#Preview("Standard TextField") {
    struct PreviewWrapper: View {
        @State private var text = ""

        var body: some View {
            VStack(spacing: 16) {
                StandardTextField("Enter text...", text: $text)
                StandardTextField("Email", text: $text, keyboardType: .email, autocapitalization: .never)
                Text("Value: \(text)")
            }
            .padding()
        }
    }
    return PreviewWrapper()
}

#Preview("Secure Input Field") {
    struct PreviewWrapper: View {
        @State private var password = ""

        var body: some View {
            VStack(spacing: 16) {
                SecureInputField("Password", text: $password)
                SecureInputField("API Key", text: $password, showToggle: true)
                Text("Value: \(password)")
            }
            .padding()
        }
    }
    return PreviewWrapper()
}

#Preview("Labeled Fields") {
    struct PreviewWrapper: View {
        @State private var username = ""
        @State private var password = ""

        var body: some View {
            Form {
                LabeledTextField("Username", placeholder: "Enter username", text: $username)
                LabeledSecureField("Password", placeholder: "Enter password", text: $password)
            }
            .padding()
        }
    }
    return PreviewWrapper()
}

#Preview("Numeric Input") {
    struct PreviewWrapper: View {
        @State private var count: Double? = 10
        @State private var percentage: Double? = 50.5

        var body: some View {
            VStack(spacing: 16) {
                NumericInputField("Count", value: $count)
                NumericInputField("Percentage", value: $percentage, decimalPlaces: 1, minimum: 0, maximum: 100)
                Text("Count: \(count.map { String(Int($0)) } ?? "nil")")
                Text("Percentage: \(percentage.map { String($0) } ?? "nil")")
            }
            .padding()
        }
    }
    return PreviewWrapper()
}
#endif
