//
//  WildcardSearchBar.swift
//  Enter Space
//
//  The strip that makes wildcards approachable. It shows the query as tokens, so
//  every `*` in the search text is its own tappable, NUMBERED chip:
//
//    [ ✱ Wildcard ]  │  IMG_ [✱1 numbers ⌄]  _final [✱2 any characters ⌄]
//
//  "Wildcard" drops a `*` into the query. Tapping a chip configures THAT wildcard
//  — any characters, letters, numbers, letters & numbers, or a custom regular
//  expression — independently of the others. The numbers are positions (the
//  first `*` is wildcard 1), so they are easy to refer to. Settings are
//  remembered by position. The row scrolls sideways, so a long query never
//  clips. See FileSearchMatcher for the matching rules.
//

import SwiftUI

struct WildcardSearchBar: View {
    @Binding var searchText: String

    @AppStorage(FileSearchWildcardSettings.levelKey) private var specsRaw = ""
    /// 0-based index of the wildcard whose custom pattern is being edited.
    @State private var editingIndex: Int?
    @State private var draft = ""

    private var specs: [WildcardSpec] { FileSearchWildcardSettings.decode(specsRaw) }

    private func spec(_ index: Int) -> WildcardSpec {
        let all = specs
        return index < all.count ? all[index] : WildcardSpec()
    }

    private func update(_ index: Int, _ change: (inout WildcardSpec) -> Void) {
        var all = specs
        while all.count <= index { all.append(WildcardSpec()) }
        change(&all[index])
        specsRaw = FileSearchWildcardSettings.encode(all)
    }

    /// The query split into literal runs and wildcards (numbered from 1).
    enum Token: Hashable {
        case text(String, Int)
        case wildcard(Int)
    }

    static func tokens(for query: String) -> [Token] {
        var out: [Token] = []
        var buffer = ""
        var number = 0
        for ch in query {
            if ch == FileSearchMatcher.wildcard {
                if !buffer.isEmpty { out.append(.text(buffer, out.count)); buffer = "" }
                out.append(.wildcard(number)); number += 1
            } else {
                buffer.append(ch)
            }
        }
        if !buffer.isEmpty { out.append(.text(buffer, out.count)) }
        return out
    }

    var body: some View {
        HStack(spacing: 10) {
            Button {
                searchText.append(FileSearchMatcher.wildcard)
            } label: {
                Label("Wildcard", systemImage: "asterisk")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize()
            .accessibilityHint("Adds a * that matches any characters in the middle of a name")

            if searchText.contains(FileSearchMatcher.wildcard) {
                Divider().frame(height: 18)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(Self.tokens(for: searchText), id: \.self) { token in
                            switch token {
                            case .text(let text, _):
                                Text(text)
                                    .font(.footnote.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .fixedSize()
                            case .wildcard(let index):
                                chip(index)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            } else {
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
        .background(.bar)
        .alert("Custom pattern for wildcard \((editingIndex ?? 0) + 1)",
               isPresented: Binding(get: { editingIndex != nil }, set: { if !$0 { editingIndex = nil } })) {
            TextField("e.g. [0-9]{4}", text: $draft)
                .autocorrectionDisabled()
            Button("Save") {
                if let i = editingIndex { update(i) { $0.custom = draft } }
                editingIndex = nil
            }
            Button("Cancel", role: .cancel) { editingIndex = nil }
        } message: {
            Text("This * will match this regular expression. For example [0-9]{4} matches exactly four digits, so IMG_*.jpg finds IMG_0412.jpg.")
        }
    }

    private func chip(_ index: Int) -> some View {
        let s = spec(index)
        let invalid = s.isInvalidCustom
        let label = s.level == .custom && !s.custom.isEmpty ? s.custom : s.level.shortTitle
        return Menu {
            Section("Wildcard \(index + 1)") {
                ForEach(WildcardLevel.allCases, id: \.self) { option in
                    Button {
                        update(index) { $0.level = option }
                        if option == .custom {
                            draft = spec(index).custom
                            editingIndex = index
                        }
                    } label: {
                        if option == s.level {
                            Label(option.title, systemImage: "checkmark")
                        } else {
                            Text(option.title)
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text("\(index + 1)")
                    .font(.caption2.weight(.bold))
                    .frame(minWidth: 16, minHeight: 16)
                    .background(Circle().fill(invalid ? Color.red : Color.accentColor))
                    .foregroundStyle(.white)
                Text(label).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.caption2)
            }
            .font(.footnote.weight(.medium))
            .padding(.leading, 4)
            .padding(.trailing, 8)
            .padding(.vertical, 3)
            .background((invalid ? Color.red : Color.accentColor).opacity(0.15), in: Capsule())
            .fixedSize()
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .accessibilityLabel("Wildcard \(index + 1), \(s.level.title)")
        .accessibilityHint(invalid ? "Custom pattern is not valid; searching plain text" : "Choose what this wildcard matches")
    }
}
