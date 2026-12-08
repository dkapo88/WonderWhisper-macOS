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
        WindowGroup(id: SettingsRouter.mainWindowID) {
            ContentView(vm: appDelegate.vm)
        }
        // No title bar band: the traffic lights sit over the sidebar and the page header
        // shares the title bar's height. Dragging any empty background moves the window.
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified(showsTitle: false))
        .windowBackgroundDragBehavior(.enabled)
        // Headless (test host, capture harness): the main window neither opens nor restores.
        .defaultLaunchBehavior(AppConfig.runsHeadless ? .suppressed : .automatic)
        .restorationBehavior(AppConfig.runsHeadless ? .disabled : .automatic)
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
