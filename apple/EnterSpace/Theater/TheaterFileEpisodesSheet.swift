//
//  TheaterFileEpisodesSheet.swift
//  Enter Space
//
//  "Episodes in This File": say by hand which episodes a file holds, for a
//  disc or long file the automatic match got wrong or couldn't place. The
//  user picks the first and last episode; Theater cuts the file into those
//  episodes in order, finding where each starts the same way the automatic
//  match does. Shared by iOS, macOS and tvOS.
//

import SwiftUI

struct TheaterFileEpisodesSheet: View {
    let fileName: String
    let season: Int
    /// The season's episode numbers (from TMDB), in order.
    let available: [Int]
    /// Why the automatic match left the file unsplit, when it says.
    let note: String?
    /// Called with the chosen episodes, or nil for "use the automatic match".
    let onSave: ([Int]?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var first: Int
    @State private var last: Int

    init(fileName: String, season: Int, available: [Int], current: [Int],
         note: String? = nil, onSave: @escaping ([Int]?) -> Void) {
        self.fileName = fileName
        self.note = note
        self.season = season
        let numbers = available.isEmpty ? Array(1...40) : available
        self.available = numbers
        self.onSave = onSave
        let start = current.first.flatMap { numbers.contains($0) ? $0 : nil } ?? numbers[0]
        let end = current.last.flatMap { numbers.contains($0) && $0 >= start ? $0 : nil } ?? start
        _first = State(initialValue: start)
        _last = State(initialValue: end)
    }

    private var chosen: [Int] { available.filter { (first...last).contains($0) } }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("First episode", selection: $first) {
                        ForEach(available, id: \.self) { Text("Episode \($0)").tag($0) }
                    }
                    Picker("Last episode", selection: $last) {
                        ForEach(available.filter { $0 >= first }, id: \.self) { Text("Episode \($0)").tag($0) }
                    }
                } header: {
                    Text(fileName)
                } footer: {
                    Text("Season \(season), episodes \(first)–\(last) play one after another. Theater finds where each one starts.")
                }
                Section {
                    #if os(tvOS)
                    Button("Save") { save(chosen) }
                    #endif
                    Button("Use Automatic Match") { save(nil) }
                } footer: {
                    if let note {
                        Text("Automatic match: \(note)")
                    }
                }
            }
            #if os(macOS)
            .formStyle(.grouped)
            #endif
            .navigationTitle("Episodes in This File")
            #if !os(tvOS)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save(chosen) }
                }
            }
            #endif
            .onChange(of: first) { _, value in
                if last < value { last = value }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 320)
        #endif
    }

    private func save(_ episodes: [Int]?) {
        onSave(episodes)
        dismiss()
    }
}
