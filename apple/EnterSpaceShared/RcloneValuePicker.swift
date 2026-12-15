//
//  RcloneValuePicker.swift
//  EnterSpaceShared
//
//  Reusable UI component for selecting rclone time/size values
//  with human-readable unit names mapped to rclone unit codes
//

import SwiftUI

// MARK: - Value Type

public enum RcloneValueType {
    case time
    case size
}

// MARK: - Time Units

public enum RcloneTimeUnit: String, CaseIterable, Identifiable {
    case milliseconds = "ms"
    case seconds = "s"
    case minutes = "m"
    case hours = "h"
    case days = "d"
    case weeks = "w"
    case months = "M"
    case years = "y"

    public var id: String { rawValue }

    public var displayName: String {
        let english: String
        switch self {
        case .milliseconds: english = "Milliseconds"
        case .seconds: english = "Seconds"
        case .minutes: english = "Minutes"
        case .hours: english = "Hours"
        case .days: english = "Days"
        case .weeks: english = "Weeks"
        case .months: english = "Months"
        case .years: english = "Years"
        }
        return NSLocalizedString(english, tableName: "Localizable", bundle: .main, value: english, comment: "")
    }

    public var shortName: String {
        let english: String
        switch self {
        case .milliseconds: english = "ms"
        case .seconds: english = "sec"
        case .minutes: english = "min"
        case .hours: english = "hr"
        case .days: english = "day"
        case .weeks: english = "wk"
        case .months: english = "mo"
        case .years: english = "yr"
        }
        return NSLocalizedString(english, tableName: "Localizable", bundle: .main, value: english, comment: "")
    }
}

// MARK: - Size Units

public enum RcloneSizeUnit: String, CaseIterable, Identifiable {
    case bytes = "B"
    case kilobytes = "K"
    case megabytes = "M"
    case gigabytes = "G"
    case terabytes = "T"
    case petabytes = "P"

    public var id: String { rawValue }

    public var displayName: String {
        let english: String
        switch self {
        case .bytes: english = "Bytes"
        case .kilobytes: english = "KB"
        case .megabytes: english = "MB"
        case .gigabytes: english = "GB"
        case .terabytes: english = "TB"
        case .petabytes: english = "PB"
        }
        return NSLocalizedString(english, tableName: "Localizable", bundle: .main, value: english, comment: "")
    }

    public var multiplier: Int64 {
        switch self {
        case .bytes: return 1
        case .kilobytes: return 1024
        case .megabytes: return 1024 * 1024
        case .gigabytes: return 1024 * 1024 * 1024
        case .terabytes: return 1024 * 1024 * 1024 * 1024
        case .petabytes: return 1024 * 1024 * 1024 * 1024 * 1024
        }
    }
}

// MARK: - Parsed Value

public struct RcloneParsedValue {
    public var numericValue: Double
    public var timeUnit: RcloneTimeUnit?
    public var sizeUnit: RcloneSizeUnit?

    /// Safely converts a Double to Int string, clamping to Int.max if needed
    public static func safeIntString(_ value: Double) -> String {
        if value >= Double(Int.max) {
            return String(Int.max)
        } else if value <= Double(Int.min) {
            return String(Int.min)
        }
        return String(Int(value))
    }

    public var rcloneString: String {
        let valueStr = numericValue.truncatingRemainder(dividingBy: 1) == 0
            ? Self.safeIntString(numericValue)
            : String(format: "%.1f", numericValue)

        if let timeUnit = timeUnit {
            return "\(valueStr)\(timeUnit.rawValue)"
        } else if let sizeUnit = sizeUnit {
            return "\(valueStr)\(sizeUnit.rawValue)"
        }
        return valueStr
    }

    public static func parse(_ value: String, type: RcloneValueType) -> RcloneParsedValue? {
        guard !value.isEmpty else { return nil }

        if type == .time {
            // Match time pattern: number + unit (ms|s|m|h|d|w|M|y)
            let pattern = "^([0-9]+(\\.[0-9]+)?)(ms|s|m|h|d|w|M|y)$"
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
                  match.numberOfRanges >= 4 else { return nil }

            let numRange = Range(match.range(at: 1), in: value)!
            let unitRange = Range(match.range(at: 3), in: value)!

            guard let num = Double(String(value[numRange])),
                  let unit = RcloneTimeUnit(rawValue: String(value[unitRange])) else { return nil }

            return RcloneParsedValue(numericValue: num, timeUnit: unit, sizeUnit: nil)
        } else {
            // Match size pattern: number + unit (B|K|M|G|T|P)
            let pattern = "^([0-9]+(\\.[0-9]+)?)([BKMGTP])$"
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
                  match.numberOfRanges >= 4 else { return nil }

            let numRange = Range(match.range(at: 1), in: value)!
            let unitRange = Range(match.range(at: 3), in: value)!

            guard let num = Double(String(value[numRange])),
                  let unit = RcloneSizeUnit(rawValue: String(value[unitRange])) else { return nil }

            return RcloneParsedValue(numericValue: num, timeUnit: nil, sizeUnit: unit)
        }
    }
}

// MARK: - Rclone Value Picker View

/// A reusable picker for entering rclone time or size values
/// with a numeric input field and a unit selector
public struct RcloneValuePicker: View {
    let label: String
    let type: RcloneValueType
    @Binding var value: String
    let placeholder: String

    @State private var numericText: String = ""
    @State private var selectedTimeUnit: RcloneTimeUnit = .days
    @State private var selectedSizeUnit: RcloneSizeUnit = .megabytes
    @State private var hasInitialized = false
    @FocusState private var isTextFieldFocused: Bool

    public init(
        label: String,
        type: RcloneValueType,
        value: Binding<String>,
        placeholder: String = ""
    ) {
        self.label = label
        self.type = type
        self._value = value
        self.placeholder = placeholder
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !label.isEmpty {
                Text(verbatim: NSLocalizedString(label, tableName: "Localizable", bundle: .main, value: label, comment: ""))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }

            HStack(alignment: .center, spacing: 8) {
                // Numeric input
                #if os(iOS)
                TextField("", text: $numericText, prompt: Text(verbatim: NSLocalizedString(placeholder.isEmpty ? "0" : placeholder, tableName: "Localizable", bundle: .main, value: placeholder.isEmpty ? "0" : placeholder, comment: "")).foregroundColor(.secondary))
                    .textFieldStyle(CapsuleInputStyle())
                    .keyboardType(.decimalPad)
                    .frame(minWidth: 100, idealWidth: 120, maxWidth: 150)
                    .focused($isTextFieldFocused)
                    .onChange(of: numericText) { _, _ in
                        updateValue()
                    }
                #else
                ZStack(alignment: .leading) {
                    // Placeholder shown when text is empty
                    if numericText.isEmpty {
                        Text(verbatim: NSLocalizedString(placeholder.isEmpty ? "0" : placeholder, tableName: "Localizable", bundle: .main, value: placeholder.isEmpty ? "0" : placeholder, comment: ""))
                            .foregroundColor(.secondary.opacity(0.6))
                            .padding(.horizontal, 12)
                    }

                    TextField("", text: $numericText)
                        .textFieldStyle(.plain)
                        .focused($isTextFieldFocused)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .onChange(of: numericText) { _, _ in
                            updateValue()
                        }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.05))
                .clipShape(Capsule())
                .overlay(Capsule().stroke(Color.secondary.opacity(0.3), lineWidth: 0.5))
                #endif

                #if os(macOS)
                Spacer()
                #endif

                // Unit picker
                if type == .time {
                    Picker("", selection: $selectedTimeUnit) {
                        ForEach(RcloneTimeUnit.allCases) { unit in
                            Text(unit.displayName).tag(unit)
                        }
                    }
                    #if os(iOS)
                    .pickerStyle(.menu)
                    #else
                    .pickerStyle(.automatic)
                    #endif
                    .frame(minWidth: 100)
                    .onChange(of: selectedTimeUnit) { _, _ in
                        updateValue()
                    }
                } else {
                    Picker("", selection: $selectedSizeUnit) {
                        ForEach(RcloneSizeUnit.allCases) { unit in
                            Text(unit.displayName).tag(unit)
                        }
                    }
                    #if os(iOS)
                    .pickerStyle(.menu)
                    #else
                    .pickerStyle(.automatic)
                    #endif
                    .frame(minWidth: 80)
                    .onChange(of: selectedSizeUnit) { _, _ in
                        updateValue()
                    }
                }

                // Clear button with extra spacing from unit picker
                if !value.isEmpty {
                    Button {
                        numericText = ""
                        value = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 18))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .frame(width: 22, height: 22)
                    .padding(.leading, 8)
                }
            }
            .labelsHidden()
        }
        .onAppear {
            if !hasInitialized {
                parseInitialValue()
                hasInitialized = true
            }
        }
        .onChange(of: value) { _, newValue in
            // External value changed, re-parse
            if !hasInitialized { return }
            parseExternalValue(newValue)
        }
    }

    private func parseInitialValue() {
        guard !value.isEmpty else { return }

        if let parsed = RcloneParsedValue.parse(value, type: type) {
            numericText = parsed.numericValue.truncatingRemainder(dividingBy: 1) == 0
                ? RcloneParsedValue.safeIntString(parsed.numericValue)
                : String(format: "%.1f", parsed.numericValue)

            if let timeUnit = parsed.timeUnit {
                selectedTimeUnit = timeUnit
            }
            if let sizeUnit = parsed.sizeUnit {
                selectedSizeUnit = sizeUnit
            }
        }
    }

    private func parseExternalValue(_ newValue: String) {
        // Only update if the external value is different from what we'd produce
        let currentProduced = produceValue()
        if newValue != currentProduced {
            if newValue.isEmpty {
                numericText = ""
            } else if let parsed = RcloneParsedValue.parse(newValue, type: type) {
                numericText = parsed.numericValue.truncatingRemainder(dividingBy: 1) == 0
                    ? RcloneParsedValue.safeIntString(parsed.numericValue)
                    : String(format: "%.1f", parsed.numericValue)

                if let timeUnit = parsed.timeUnit {
                    selectedTimeUnit = timeUnit
                }
                if let sizeUnit = parsed.sizeUnit {
                    selectedSizeUnit = sizeUnit
                }
            }
        }
    }

    private func updateValue() {
        value = produceValue()
    }

    private func produceValue() -> String {
        guard !numericText.isEmpty, let num = Double(numericText), num > 0 else {
            return ""
        }

        let valueStr = num.truncatingRemainder(dividingBy: 1) == 0
            ? RcloneParsedValue.safeIntString(num)
            : String(format: "%.1f", num)

        if type == .time {
            return "\(valueStr)\(selectedTimeUnit.rawValue)"
        } else {
            return "\(valueStr)\(selectedSizeUnit.rawValue)"
        }
    }
}

// MARK: - Compact Variant

/// A more compact inline variant of the picker
public struct RcloneValuePickerCompact: View {
    let type: RcloneValueType
    @Binding var value: String
    let placeholder: String

    @State private var numericText: String = ""
    @State private var selectedTimeUnit: RcloneTimeUnit = .days
    @State private var selectedSizeUnit: RcloneSizeUnit = .megabytes
    @State private var hasInitialized = false
    @FocusState private var isTextFieldFocused: Bool

    public init(
        type: RcloneValueType,
        value: Binding<String>,
        placeholder: String = "0"
    ) {
        self.type = type
        self._value = value
        self.placeholder = placeholder
    }

    public var body: some View {
        HStack(spacing: 12) {
            // Text field on left
            #if os(iOS)
            TextField("", text: $numericText, prompt: Text(placeholder).foregroundColor(.secondary))
                .textFieldStyle(CapsuleInputStyle())
                .keyboardType(.decimalPad)
                .frame(minWidth: 100, idealWidth: 120, maxWidth: 150)
                .focused($isTextFieldFocused)
                .onChange(of: numericText) { _, _ in
                    updateValue()
                }
            #else
            ZStack(alignment: .leading) {
                // Placeholder shown when text is empty
                if numericText.isEmpty {
                    Text(placeholder)
                        .foregroundColor(.secondary.opacity(0.6))
                        .padding(.horizontal, 12)
                }

                TextField("", text: $numericText)
                    .textFieldStyle(.plain)
                    .focused($isTextFieldFocused)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .onChange(of: numericText) { _, _ in
                        updateValue()
                    }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.05))
            .clipShape(Capsule())
            .overlay(Capsule().stroke(Color.secondary.opacity(0.3), lineWidth: 0.5))

            Spacer()
            #endif

            // Unit picker on far right
            if type == .time {
                Picker("", selection: $selectedTimeUnit) {
                    ForEach(RcloneTimeUnit.allCases) { unit in
                        Text(unit.displayName).tag(unit)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .onChange(of: selectedTimeUnit) { _, _ in
                    updateValue()
                }
            } else {
                Picker("", selection: $selectedSizeUnit) {
                    ForEach(RcloneSizeUnit.allCases) { unit in
                        Text(unit.displayName).tag(unit)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .onChange(of: selectedSizeUnit) { _, _ in
                    updateValue()
                }
            }
        }
        .labelsHidden()
        .onAppear {
            if !hasInitialized {
                parseInitialValue()
                hasInitialized = true
            }
        }
    }

    private func parseInitialValue() {
        guard !value.isEmpty else { return }

        if let parsed = RcloneParsedValue.parse(value, type: type) {
            numericText = parsed.numericValue.truncatingRemainder(dividingBy: 1) == 0
                ? RcloneParsedValue.safeIntString(parsed.numericValue)
                : String(format: "%.1f", parsed.numericValue)

            if let timeUnit = parsed.timeUnit {
                selectedTimeUnit = timeUnit
            }
            if let sizeUnit = parsed.sizeUnit {
                selectedSizeUnit = sizeUnit
            }
        }
    }

    private func updateValue() {
        guard !numericText.isEmpty, let num = Double(numericText), num > 0 else {
            value = ""
            return
        }

        let valueStr = num.truncatingRemainder(dividingBy: 1) == 0
            ? RcloneParsedValue.safeIntString(num)
            : String(format: "%.1f", num)

        if type == .time {
            value = "\(valueStr)\(selectedTimeUnit.rawValue)"
        } else {
            value = "\(valueStr)\(selectedSizeUnit.rawValue)"
        }
    }
}

// MARK: - Preview

#if DEBUG
#Preview("Time Picker") {
    struct PreviewWrapper: View {
        @State private var maxAge = "30d"
        @State private var minAge = ""

        var body: some View {
            Form {
                Section("Age Filters") {
                    RcloneValuePicker(
                        label: "Max Age",
                        type: .time,
                        value: $maxAge,
                        placeholder: "30"
                    )

                    RcloneValuePicker(
                        label: "Min Age",
                        type: .time,
                        value: $minAge,
                        placeholder: "7"
                    )
                }

                Section("Current Values") {
                    Text("Max Age: \(maxAge.isEmpty ? "(empty)" : maxAge)")
                    Text("Min Age: \(minAge.isEmpty ? "(empty)" : minAge)")
                }
            }
            .padding()
        }
    }
    return PreviewWrapper()
}

#Preview("Size Picker") {
    struct PreviewWrapper: View {
        @State private var maxSize = "1G"
        @State private var minSize = ""

        var body: some View {
            Form {
                Section("Size Filters") {
                    RcloneValuePicker(
                        label: "Max Size",
                        type: .size,
                        value: $maxSize,
                        placeholder: "100"
                    )

                    RcloneValuePicker(
                        label: "Min Size",
                        type: .size,
                        value: $minSize,
                        placeholder: "1"
                    )
                }

                Section("Current Values") {
                    Text("Max Size: \(maxSize.isEmpty ? "(empty)" : maxSize)")
                    Text("Min Size: \(minSize.isEmpty ? "(empty)" : minSize)")
                }
            }
            .padding()
        }
    }
    return PreviewWrapper()
}

#Preview("Compact Variant") {
    struct PreviewWrapper: View {
        @State private var value = "7d"

        var body: some View {
            Form {
                HStack {
                    Text("Keep versions for")
                    Spacer()
                    RcloneValuePickerCompact(type: .time, value: $value)
                }

                Text("Value: \(value)")
            }
            .padding()
        }
    }
    return PreviewWrapper()
}
#endif
