//
//  FileCopyStatusView.swift
//  Enter Space
//
//  Displays file copy operations status
//

import SwiftUI

struct FileCopyStatusView: View {
    let contextId: String // Only show operations for this context/window
    @ObservedObject var copyManager = FileCopyManager.shared

    private var contextOperations: [CopyOperation] {
        copyManager.operations(forContext: contextId)
    }

    private var activeCount: Int {
        copyManager.activeOperationsCount(forContext: contextId)
    }

    private var completedCount: Int {
        copyManager.completedOperationsCount(forContext: contextId)
    }

    private var failedCount: Int {
        copyManager.failedOperationsCount(forContext: contextId)
    }

    /// Height of a single transfer row (approx)
    private let rowHeight: CGFloat = 60

    var body: some View {
        if copyManager.hasOperations(forContext: contextId) {
            let contentHeight = min(300, max(rowHeight, CGFloat(contextOperations.count) * rowHeight))

                VStack(spacing: 0) {
                    // Header with collapse/expand button
                    Button(action: {
                        withAnimation {
                            copyManager.isExpanded.toggle()
                        }
                    }) {
                        HStack {
                            Image(systemName: copyManager.isExpanded ? "chevron.down" : "chevron.right")
                                .font(.caption)

                            Text("File Operations")
                                .font(.headline)

                            Spacer()

                            // Status badges
                            if activeCount > 0 {
                                HStack(spacing: 4) {
                                    ProgressView()
                                        .scaleEffect(0.7)
                                    Text("\(activeCount)")
                                        .font(.caption)
                                        .foregroundColor(.blue)
                                }
                            }

                            if failedCount > 0 {
                                Text("\(failedCount)")
                                    .font(.caption)
                                    .foregroundColor(.red)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.gray.opacity(0.1))
                    }
                    .buttonStyle(.plain)

                    // Expanded operations list
                    if copyManager.isExpanded {
                        Divider()

                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(contextOperations) { operation in
                                    OperationRowView(operation: operation)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 8)

                                    if operation.id != contextOperations.last?.id {
                                        Divider()
                                    }
                                }
                            }
                        }
                        .frame(height: contentHeight)

                        Divider()

                        // Clear buttons
                        if completedCount > 0 || failedCount > 0 || activeCount > 0 {
                            HStack(spacing: 16) {
                                if activeCount > 0 {
                                    Button(action: {
                                        withAnimation {
                                            copyManager.cancelAllOperations(forContext: contextId)
                                        }
                                    }) {
                                        Text("Cancel All")
                                            .font(.caption)
                                            .foregroundColor(.orange)
                                    }
                                    .buttonStyle(.plain)
                                }

                                if completedCount > 0 {
                                    Button(action: {
                                        withAnimation {
                                            copyManager.removeCompletedOperations(forContext: contextId)
                                        }
                                    }) {
                                        Text("Clear Completed (\(completedCount))")
                                            .font(.caption)
                                            .foregroundColor(.blue)
                                    }
                                    .buttonStyle(.plain)
                                }

                                if failedCount > 0 {
                                    Button(action: {
                                        withAnimation {
                                            copyManager.removeFailedOperations(forContext: contextId)
                                        }
                                    }) {
                                        Text("Clear Failed (\(failedCount))")
                                            .font(.caption)
                                            .foregroundColor(.red)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 6)
                        }
                    }
                }
                #if os(macOS)
                .background(Color(nsColor: .controlBackgroundColor))
                #else
                .background(Color(uiColor: .secondarySystemBackground))
                #endif
                .frame(height: copyManager.isExpanded ? nil : 44)
        }
    }
}

struct OperationRowView: View {
    let operation: CopyOperation
    @ObservedObject var copyManager = FileCopyManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                // Icon based on status
                Image(systemName: statusIcon)
                    .foregroundColor(statusColor)
                    .font(.caption)

                // File name
                Text(operation.fileName)
                    .font(.subheadline)
                    .lineLimit(1)

                Spacer()

                // Cancel button for active transfers
                if operation.status == .copying || operation.status == .pending {
                    Button(action: {
                        withAnimation {
                            copyManager.cancelOperation(operationId: operation.id)
                        }
                    }) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.body)
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                }

                // Status text or progress percentage
                if operation.status == .copying {
                    Text("\(Int(operation.progress * 100))%")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else if operation.status == .cancelled {
                    Text("Cancelled")
                        .font(.caption)
                        .foregroundColor(.orange)
                } else {
                    Text(statusText)
                        .font(.caption)
                        .foregroundColor(statusColor)
                }
            }

            // Progress bar for active operations
            if operation.status == .copying || operation.status == .pending {
                ProgressView(value: operation.progress)
                    .progressViewStyle(.linear)
                    .scaleEffect(y: 0.5)
            }

            // Source and destination info
            HStack(spacing: 4) {
                Text(sourceDescription)
                    .font(.caption2)
                    .foregroundColor(.secondary)

                Image(systemName: "arrow.right")
                    .font(.caption2)
                    .foregroundColor(.secondary)

                Text(destinationDescription)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            // Error message if failed
            if let error = operation.error {
                Text(error)
                    .font(.caption2)
                    .foregroundColor(.red)
                    .lineLimit(2)
            }
        }
    }

    private var statusIcon: String {
        switch operation.status {
        case .pending:
            return "clock"
        case .copying:
            return "arrow.triangle.2.circlepath"
        case .completed:
            return "checkmark.circle.fill"
        case .failed:
            return "xmark.circle.fill"
        case .cancelled:
            return "minus.circle.fill"
        }
    }

    private var statusColor: Color {
        switch operation.status {
        case .pending:
            return .orange
        case .copying:
            return .blue
        case .completed:
            return .green
        case .failed:
            return .red
        case .cancelled:
            return .orange
        }
    }

    private var statusText: String {
        switch operation.status {
        case .pending:
            return "Waiting"
        case .copying:
            return "Copying"
        case .completed:
            return "Done"
        case .failed:
            return "Failed"
        case .cancelled:
            return "Cancelled"
        }
    }

    private var sourceDescription: String {
        if let remote = operation.sourceRemote {
            return "\(remote):"
        } else {
            return "Local"
        }
    }

    private var destinationDescription: String {
        if let remote = operation.destinationRemote {
            return "\(remote):"
        } else {
            return "Local"
        }
    }
}

#Preview {
    FileCopyStatusView(contextId: "preview")
}
