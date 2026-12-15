//
//  FileRowView.swift
//  Enter Space
//
//  Created by Blaine Miller on 5/20/25.
//

import SwiftUI

struct FileRowView: View {
    let file: File
    var isSelected: Bool = false

    var body: some View {
        HStack {
            // Selection checkbox/indicator
            if isSelected {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.accentColor)
                    .font(.body)
            }

            Image(systemName: iconName(for: file.fileType))
                .foregroundColor(.gray)
            Text(file.name)
            Spacer()
        }
        .padding(.vertical, 2)
        .padding(.horizontal, 4)
        .background(isSelected ? Color.accentColor.opacity(0.1) : Color.clear)
        .cornerRadius(4)
    }
    
    private func iconName(for type: fileTypes) -> String {
        switch type {
        case .video: return "film"
        case .image: return "photo"
        case .directory: return "folder"
        case .document: return "doc"
        case .audio: return "music.note"
        default: return "questionmark"
        }
    }
}
