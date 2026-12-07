//
//  WonderWhisperApp.swift
//  WonderWhisper
//
//  Created by Dane Kapoor on 4/9/25.
//

import SwiftUI
import AppKit
import Combine

@main
struct WonderWhisperApp: App {
    init() {
        // Before anything writes preferences: tells an existing install from a new one.
        ParakeetModelDefaults.migrateAtLaunch()
        QwenSelfTest.runIfRequested()
        // Read-only MCP server for agents, off unless turned on in Settings. Started here so it
        // runs even when no window opens.
        MCPServerController.shared.startIfEnabled()
    }

    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // Built on demand: the app delegate opens it at a normal launch, never at a login-item
        // or background launch, so the menu bar app starts without constructing it.
        WindowGroup(id: SettingsRouter.mainWindowID) {
            ContentView(vm: appDelegate.vm)
        }
        .defaultLaunchBehavior(.suppressed)
        .commands {
            // Mac convention puts "Check for Updates…" in the app menu, directly under
            // "About". CommandGroup(after: .appInfo) is the only placement AppKit exposes
            // for that slot.
            CommandGroup(after: .appInfo) {
                CheckForUpdatesMenuItem()
            }
        }

        // Native Settings window: Cmd+, and the app menu's "Settings…" item come for free.
        Settings {
            SettingsRootView(vm: appDelegate.vm)
        }
    }
}

/// "Check for Updates…" for the app menu. Kept as its own view so it can observe the updater
/// and disable itself while a check is already running.
private struct CheckForUpdatesMenuItem: View {
    @ObservedObject private var updater = UpdaterController.shared

    var body: some View {
        Button("Check for Updates…") { updater.checkForUpdates() }
            .disabled(!updater.canCheckForUpdates)
    }
}
