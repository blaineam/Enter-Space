//
//  FilesDiagnosticsView.swift
//  EnterSpace
//
//  Settings > Files: export a plain-text Files diagnostics report (no secrets,
//  remote names, file names or paths) and reset the Files connection without
//  removing the domain or touching user data.
//

import SwiftUI
import UniformTypeIdentifiers

/// The diagnostics text as a document, so `.fileExporter` can offer the system
/// "save to Files" picker. (A `ShareLink` on a string inside this settings sheet
/// opened the sort menu of the screen underneath instead of a share sheet.)
struct FilesDiagnosticsDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    var text: String
    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws {
        text = String(data: configuration.file.regularFileContents ?? Data(), encoding: .utf8) ?? ""
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

struct FilesDiagnosticsView: View {
    @State private var report = ""
    @State private var isResetting = false
    @State private var didReset = false
    @State private var isExporting = false
    @State private var needSignIn: [String] = FileProviderHealer.remotesNeedingSignIn()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(needSignIn, id: \.self) { name in
                Label("Re-authorize \(name)", systemImage: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
            }
            if report.isEmpty {
                Button {
                    Task { report = await FileProviderHealer.diagnosticsReport() }
                } label: {
                    Label("Prepare Files Diagnostics", systemImage: "doc.text.magnifyingglass")
                }
                .buttonStyle(.borderless)
            } else {
                Button {
                    isExporting = true
                } label: {
                    Label("Share Files Diagnostics", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.borderless)
            }

            Button {
                isResetting = true
                Task {
                    await FileProviderHealer.resetConnection(reason: "user reset")
                    isResetting = false
                    didReset = true
                    report = ""
                    needSignIn = FileProviderHealer.remotesNeedingSignIn()
                }
            } label: {
                HStack {
                    Label("Reset Files Connection", systemImage: "arrow.clockwise")
                    if isResetting { Spacer(); ProgressView() }
                    else if didReset { Spacer(); Image(systemName: "checkmark").foregroundColor(.green) }
                }
            }
            .buttonStyle(.borderless)
            .disabled(isResetting)

            Text("Reset Files Connection clears any pending Files error and refreshes the listing. It keeps Enter Space in Files and does not touch your files. The diagnostics report lists the recent Files errors with the time and the part of Enter Space that raised them, the app and OS version. It has no file names, remote names or passwords.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .fileExporter(isPresented: $isExporting,
                      document: FilesDiagnosticsDocument(text: report),
                      contentType: .plainText,
                      defaultFilename: "EnterSpace-Files-Diagnostics") { _ in }
    }
}
