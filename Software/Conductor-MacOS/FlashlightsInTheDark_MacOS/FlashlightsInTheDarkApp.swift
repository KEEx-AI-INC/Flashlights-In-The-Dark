//
//  FlashlightsInTheDarkApp.swift
//  FlashlightsInTheDark
//
//  Created by Jonathan Nelson on 5/15/25.
//

import SwiftUI
import AppKit

@main
struct FlashlightsInTheDarkApp: App {
    @StateObject private var state = ConsoleState()
    @StateObject private var tap = LocalPracticeState()
    @StateObject private var flock = LiveTapFlockCoordinator()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView(tap: tap, flock: flock)
                .background(PerformanceWindow().frame(width: 0, height: 0))
                .onAppear {
                    appDelegate.state = state
                    // Immediately bootstrap network
                    if NSClassFromString("XCTestCase") == nil && ProcessInfo.processInfo.environment["FLASHLIGHTS_DISABLE_NETWORK"] != "1" {
                        Task { await state.startNetwork() }
                    }
                }
        }
        .environmentObject(state)
        .commands {
            MenuCommands(state: state)
        }
    }
}
// Define a no-op stub to satisfy XCTest force-load symbol when built with -enable-testing
@_cdecl("__swift_FORCE_LOAD_$_XCTestSwiftSupport")
public func __swift_FORCE_LOAD_$_XCTestSwiftSupport() {}
