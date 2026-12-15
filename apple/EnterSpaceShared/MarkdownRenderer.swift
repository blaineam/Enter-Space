//
//  MarkdownRenderer.swift
//  EnterSpaceShared
//
//  Lightweight Markdown → HTML renderer used by the in-app code editor's
//  preview button AND by the file browser's "Open in Browser" action so
//  .md files render the same way in both surfaces. Handles the common
//  GitHub-flavored subset: ATX headers, **bold** / *italic*, `code` and
//  fenced code blocks, ordered + unordered lists, blockquotes, horizontal
//  rules, links, images (so shields.io badges work), and tables with
//  per-column alignment. Not a full CommonMark parser.
//

import Foundation

public enum MarkdownRenderer {

    public static let supportedExtensions: Set<String> = [
        "md", "markdown", "mdown", "mkd"
    ]

    public static func isMarkdown(_ filename: String) -> Bool {
        let ext = (filename as NSString).pathExtension.lowercased()
        return supportedExtensions.contains(ext)
    }

    /// Render markdown source to a self-contained styled HTML document.
    /// `title` becomes the `<title>` and is shown in the browser tab.
    public static func renderToHTML(_ markdown: String, title: String) -> String {
        var body = ""
        var inCodeFence = false
        var codeLang = ""
        var codeBuffer: [String] = []
        var inList = false
        var listKind: String = "ul"
        var paragraphBuffer: [String] = []
        var tableHeader: [String]?
        var tableRows: [[String]] = []
        var tableAlign: [String] = []

        func flushParagraph() {
            guard !paragraphBuffer.isEmpty else { return }
            let text = paragraphBuffer.joined(separator: " ")
            body += "<p>\(applyInline(text))</p>\n"
            paragraphBuffer.removeAll()
        }
        func closeList() {
            if inList { body += "</\(listKind)>\n"; inList = false }
        }
        func splitRow(_ s: String) -> [String] {
            var trimmed = s.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("|") { trimmed.removeFirst() }
            if trimmed.hasSuffix("|") { trimmed.removeLast() }
            return trimmed.split(separator: "|", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
        }
        func flushTable() {
            guard let header = tableHeader else { return }
            body += "<table>\n<thead><tr>"
            for (idx, cell) in header.enumerated() {
                let align = idx < tableAlign.count ? tableAlign[idx] : ""
                let style = align.isEmpty ? "" : " style=\"text-align:\(align)\""
                body += "<th\(style)>\(applyInline(cell))</th>"
            }
            body += "</tr></thead>\n<tbody>\n"
            for row in tableRows {
                body += "<tr>"
                for (idx, cell) in row.enumerated() {
                    let align = idx < tableAlign.count ? tableAlign[idx] : ""
                    let style = align.isEmpty ? "" : " style=\"text-align:\(align)\""
                    body += "<td\(style)>\(applyInline(cell))</td>"
                }
                body += "</tr>\n"
            }
            body += "</tbody></table>\n"
            tableHeader = nil
            tableRows.removeAll()
            tableAlign.removeAll()
        }

        let lines = markdown.split(separator: "\n", omittingEmptySubsequences: false)
        var i = 0
        while i < lines.count {
            let line = String(lines[i])
            if line.hasPrefix("```") {
                flushTable()
                if inCodeFence {
                    let escaped = codeBuffer.joined(separator: "\n")
                        .replacingOccurrences(of: "&", with: "&amp;")
                        .replacingOccurrences(of: "<", with: "&lt;")
                        .replacingOccurrences(of: ">", with: "&gt;")
                    body += "<pre><code class=\"lang-\(codeLang)\">\(escaped)</code></pre>\n"
                    codeBuffer.removeAll()
                    inCodeFence = false
                    codeLang = ""
                } else {
                    flushParagraph(); closeList()
                    inCodeFence = true
                    codeLang = String(line.dropFirst(3))
                }
                i += 1; continue
            }
            if inCodeFence { codeBuffer.append(line); i += 1; continue }

            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // GFM tables: header line | separator line | body rows
            if tableHeader == nil,
               trimmed.contains("|"),
               i + 1 < lines.count {
                let next = String(lines[i + 1]).trimmingCharacters(in: .whitespaces)
                if next.contains("|"),
                   next.range(of: #"^\|?\s*:?-+:?\s*(\|\s*:?-+:?\s*)+\|?$"#, options: .regularExpression) != nil {
                    flushParagraph(); closeList()
                    tableHeader = splitRow(trimmed)
                    let separators = splitRow(next)
                    tableAlign = separators.map { spec -> String in
                        let l = spec.hasPrefix(":")
                        let r = spec.hasSuffix(":")
                        switch (l, r) {
                        case (true, true):  return "center"
                        case (false, true): return "right"
                        case (true, false): return "left"
                        default:            return ""
                        }
                    }
                    i += 2
                    continue
                }
            }
            if tableHeader != nil {
                if trimmed.contains("|") {
                    tableRows.append(splitRow(trimmed))
                    i += 1; continue
                }
                flushTable()
            }

            if trimmed.isEmpty {
                flushParagraph(); closeList()
                i += 1; continue
            }
            if let match = trimmed.range(of: #"^(#{1,6})\s+(.+)$"#, options: .regularExpression) {
                flushParagraph(); closeList()
                let content = String(trimmed[match])
                let hashes = content.prefix(while: { $0 == "#" })
                let level = min(6, hashes.count)
                let text = content.dropFirst(level).trimmingCharacters(in: .whitespaces)
                body += "<h\(level)>\(applyInline(text))</h\(level)>\n"
                i += 1; continue
            }
            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                flushParagraph(); closeList()
                body += "<hr/>\n"
                i += 1; continue
            }
            if trimmed.hasPrefix("> ") {
                flushParagraph(); closeList()
                let inner = String(trimmed.dropFirst(2))
                body += "<blockquote><p>\(applyInline(inner))</p></blockquote>\n"
                i += 1; continue
            }
            if let m = trimmed.range(of: #"^[-*+]\s+(.+)$"#, options: .regularExpression) {
                flushParagraph()
                if !inList || listKind != "ul" {
                    closeList()
                    body += "<ul>\n"
                    inList = true; listKind = "ul"
                }
                let content = String(trimmed[m])
                let item = String(content.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                body += "<li>\(applyInline(item))</li>\n"
                i += 1; continue
            }
            if let m = trimmed.range(of: #"^\d+\.\s+(.+)$"#, options: .regularExpression) {
                flushParagraph()
                if !inList || listKind != "ol" {
                    closeList()
                    body += "<ol>\n"
                    inList = true; listKind = "ol"
                }
                let content = String(trimmed[m])
                if let dot = content.firstIndex(of: ".") {
                    let item = String(content[content.index(after: dot)...]).trimmingCharacters(in: .whitespaces)
                    body += "<li>\(applyInline(item))</li>\n"
                }
                i += 1; continue
            }
            paragraphBuffer.append(trimmed)
            i += 1
        }
        flushParagraph(); closeList(); flushTable()
        if inCodeFence {
            // Unterminated fence: same escaping as a closed one (it used to
            // escape only `<`, leaving `&` / `>` to be read as markup).
            body += "<pre><code>\(escapeHTML(codeBuffer.joined(separator: "\n")))</code></pre>\n"
        }
        // The title is the file name, which may legitimately contain `<`, `>`
        // or `&` on most remotes; unescaped it could close <title> and inject.
        return previewShell(title: escapeHTML(title), body: body)
    }

    private static func escapeHTML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func applyInline(_ s: String) -> String {
        var out = s
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        out = out.replacingOccurrences(of: #"`([^`]+)`"#,
                                       with: "<code>$1</code>",
                                       options: .regularExpression)
        out = out.replacingOccurrences(of: #"\*\*([^*]+)\*\*"#,
                                       with: "<strong>$1</strong>",
                                       options: .regularExpression)
        out = out.replacingOccurrences(of: #"\*([^*]+)\*"#,
                                       with: "<em>$1</em>",
                                       options: .regularExpression)
        // [![alt](src)](url) — shields.io badges wrapped in their target
        out = out.replacingOccurrences(of: #"\[!\[([^\]]*)\]\(([^)]+)\)\]\(([^)]+)\)"#,
                                       with: "<a href=\"$3\"><img src=\"$2\" alt=\"$1\"/></a>",
                                       options: .regularExpression)
        // ![alt](src) — plain image
        out = out.replacingOccurrences(of: #"!\[([^\]]*)\]\(([^)]+)\)"#,
                                       with: "<img src=\"$2\" alt=\"$1\"/>",
                                       options: .regularExpression)
        // [text](url) — link
        out = out.replacingOccurrences(of: #"\[([^\]]+)\]\(([^)]+)\)"#,
                                       with: "<a href=\"$2\">$1</a>",
                                       options: .regularExpression)
        return out
    }

    private static func previewShell(title: String, body: String) -> String {
        return """
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1.0" />
        <title>\(title)</title>
        <style>
        :root { color-scheme: light dark; }
        body { font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", sans-serif;
               max-width: 760px; margin: 0 auto; padding: 24px;
               line-height: 1.55; color: #1d1d1f; background: #ffffff; }
        h1, h2, h3, h4, h5, h6 { font-weight: 600; line-height: 1.25; margin-top: 1.6em; }
        h1 { font-size: 2.0em; border-bottom: 1px solid #e1e4e8; padding-bottom: 0.3em; }
        h2 { font-size: 1.5em; border-bottom: 1px solid #e1e4e8; padding-bottom: 0.3em; }
        h3 { font-size: 1.2em; }
        a { color: #0a84ff; text-decoration: none; }
        a:hover { text-decoration: underline; }
        code { background: rgba(135, 131, 120, 0.15); padding: 2px 6px; border-radius: 4px;
               font-family: ui-monospace, "SF Mono", Menlo, monospace; font-size: 0.92em; }
        pre { background: rgba(135, 131, 120, 0.10); padding: 12px 14px; border-radius: 8px;
              overflow-x: auto; font-family: ui-monospace, "SF Mono", Menlo, monospace;
              font-size: 0.88em; }
        pre code { background: transparent; padding: 0; border-radius: 0; }
        blockquote { border-left: 4px solid #d0d7de; margin: 1em 0; padding: 0 1em; color: #57606a; }
        ul, ol { padding-left: 1.6em; }
        li { margin: 0.3em 0; }
        hr { border: none; height: 1px; background: #d0d7de; margin: 2em 0; }
        img { max-width: 100%; height: auto; vertical-align: middle; }
        table { border-collapse: collapse; margin: 1em 0; display: block; overflow-x: auto;
                max-width: 100%; }
        thead th { background: rgba(135, 131, 120, 0.10); }
        th, td { border: 1px solid #d0d7de; padding: 6px 12px; text-align: left;
                 vertical-align: top; }
        @media (prefers-color-scheme: dark) {
          body { color: #e6edf3; background: #0d1117; }
          h1, h2 { border-bottom-color: #30363d; }
          code, pre { background: rgba(110, 118, 129, 0.4); }
          a { color: #2f81f7; }
          blockquote { border-left-color: #3d444c; color: #8b949e; }
          hr { background: #30363d; }
          th, td { border-color: #30363d; }
          thead th { background: rgba(110, 118, 129, 0.25); }
        }
        </style>
        </head>
        <body>
        \(body)
        </body>
        </html>
        """
    }
}
