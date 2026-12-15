//
//  WatchVolumeControl.swift
//  EnterSpaceWatch
//
//  The Digital Crown → volume binding for video and audio playback.
//
//  watchOS does NOT hand the crown to system volume on its own. Outside the
//  system Now Playing app, the crown adjusts volume only while a volume
//  control holds crown focus — `WKInterfaceVolumeControl`, or AVKit's
//  `VideoPlayer` chrome when it is interactive. The player disables
//  `VideoPlayer` (so its chrome can never take a tap), which also removed
//  its crown binding, and the player then left the crown unbound on the
//  assumption the system would pick it up. It did not: turning the crown
//  during video did nothing at all.
//
//  This is Apple's own volume control, focused so the crown drives it. It
//  moves the WATCH's output volume (origin `.local`) — the one level there
//  is, which persists across items and launches without our help — and draws
//  the system's own level ring while the crown turns.
//

#if os(watchOS)
import SwiftUI
import WatchKit

struct WatchVolumeControl: WKInterfaceObjectRepresentable {

    /// Whether the crown should drive volume right now. Re-focusing on every
    /// update is harmless and wins the crown back after anything else (a menu
    /// row, a sheet) held focus.
    var focused: Bool = true

    func makeWKInterfaceObject(context: Context) -> WKInterfaceVolumeControl {
        let control = WKInterfaceVolumeControl(origin: .local)
        control.setTintColor(.white)
        // Focus once the object is in the hierarchy; focusing it synchronously
        // inside make is too early to take.
        DispatchQueue.main.async { if focused { control.focus() } }
        return control
    }

    func updateWKInterfaceObject(_ control: WKInterfaceVolumeControl, context: Context) {
        if focused { control.focus() } else { control.resignFocus() }
    }
}
#endif
