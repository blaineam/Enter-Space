//
//  NetworkStatus.swift
//  EnterSpace
//
//  Created by Blaine Miller on 6/12/25.
//

import Foundation
import Network
import SwiftUI

class NetworkStatus {
    static let shared = NetworkStatus()
    
    nonisolated(unsafe) private var monitor: NWPathMonitor?
    nonisolated(unsafe) private var queue = DispatchQueue.global(qos: .background)
    
    private init() {
        startMonitoring()
    }
    
    private func startMonitoring() {
        monitor = NWPathMonitor()
        monitor?.start(queue: queue)
    }
    
    func networkUpdates() -> AsyncStream<Bool> {
        return AsyncStream { continuation in

            self.monitor?.pathUpdateHandler = { path in
                let isConnected = path.status == .satisfied
                continuation.yield(isConnected)
            }

            // Detach only the handler when the consuming view goes away.
            // Cancelling the shared monitor here (the previous behavior)
            // permanently killed `currentPath` for the WHOLE app — every
            // later isCurrentNetworkExpensive/isCurrentNetworkCellular
            // read returned false and the Wi-Fi-only sync gates stopped
            // gating.
            continuation.onTermination = { @Sendable [weak self] _ in
                self?.monitor?.pathUpdateHandler = nil
            }
        }
    }

    nonisolated private func stopMonitoring() {
        monitor?.cancel()
        monitor = nil
    }

    deinit {
        stopMonitoring()
    }

    /// Returns true if the current network path is expensive (cellular, personal hotspot)
    /// or constrained (Low Data Mode enabled). Use this to skip scheduled syncs on costly connections.
    var isCurrentNetworkExpensive: Bool {
        guard let path = monitor?.currentPath else { return false }
        return path.isExpensive || path.isConstrained
    }

    /// Static accessor for the shared instance's expensive network state.
    static var isCurrentNetworkExpensive: Bool {
        return shared.isCurrentNetworkExpensive
    }

    /// True only when the path actually rides a CELLULAR interface.
    /// Distinct from `isCurrentNetworkExpensive`: hotspot Wi-Fi and Low
    /// Data Mode networks are expensive/constrained but NOT cellular —
    /// a user-initiated sync may proceed there, while the cellular hard
    /// cap ("nothing downloads on cellular" for Wi-Fi-only pins) holds.
    var isCurrentNetworkCellular: Bool {
        guard let path = monitor?.currentPath else { return false }
        return path.usesInterfaceType(.cellular)
    }

    static var isCurrentNetworkCellular: Bool {
        return shared.isCurrentNetworkCellular
    }
}

struct ObserveNetworkStatus: ViewModifier {
    
    @State private var isConnected: Bool = true
    
    private let action: ((_ status: Bool) -> Void)?
    
    init(_ action: ((_ status: Bool) -> Void)? = nil) {
        self.action = action
    }
    
    func body(content: Content) -> some View {
        
        ZStack {
            content
            
            if !isConnected {
                
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .ignoresSafeArea()
                
                ContentUnavailableView(
                    "No Internet Connection",
                    systemImage: "network.slash",
                    description: Text("This app requires an active internet connection.")
                )
            }
        }
        .animation(.easeInOut, value: isConnected)
        .task {
            for await status in NetworkStatus.shared.networkUpdates() {
                isConnected = status
                action?(status)
            }
        }
    }
}

 extension View {
     func needsInternet(action: ((_ status: Bool) -> Void)? = nil) -> some View {
        self.modifier(ObserveNetworkStatus(action))
    }
}
