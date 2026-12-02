import AppKit
import HindsCore
import SwiftUI

extension Color {
    /// The "Cinema" gold of the TV app.
    static let hindsGold = Color(red: 0xF2 / 255, green: 0xB3 / 255, blue: 0x3D / 255)
    static let hindsLive = Color(red: 0xFF / 255, green: 0x5A / 255, blue: 0x4E / 255)
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var onTerminate: (@MainActor () -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Free the provider connection on the way out.
    func applicationWillTerminate(_ notification: Notification) { onTerminate?() }
}

@main
struct HindsTVApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("Hinds TV") {
            RootView()
                .environmentObject(model)
                .environmentObject(model.player)
                .tint(.hindsGold)
                .frame(minWidth: 900, minHeight: 560)
                .onAppear { delegate.onTerminate = { [weak model] in model?.player.stop() } }
        }
        .commands { HindsCommands(model: model) }

        Settings {
            SettingsView()
                .environmentObject(model)
                .tint(.hindsGold)
        }
    }
}

struct HindsCommands: Commands {
    @ObservedObject var model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {}
        CommandMenu("Playback") {
            Button("Play / Pause") { model.player.togglePause() }
                .keyboardShortcut("p", modifiers: [.command])
            Button("Stop") { model.player.stop() }
                .keyboardShortcut(".", modifiers: [.command])
            Divider()
            Button("Channel Up") { model.zap(-1) }
                .keyboardShortcut(.upArrow, modifiers: [.command])
                .disabled(model.section != .live)
            Button("Channel Down") { model.zap(1) }
                .keyboardShortcut(.downArrow, modifiers: [.command])
                .disabled(model.section != .live)
            Button("Previous Channel") { model.previousChannel() }
                .keyboardShortcut(.delete, modifiers: [.command])
                .disabled(model.section != .live)
            Divider()
            Button("Back 30 Seconds") { model.player.seek(by: -30) }
                .keyboardShortcut(.leftArrow, modifiers: [.command])
            Button("Forward 30 Seconds") { model.player.seek(by: 30) }
                .keyboardShortcut(.rightArrow, modifiers: [.command])
            Divider()
            Button(model.playerOnly ? "Show Lists" : "Player Only") { model.playerOnly.toggle() }
                .keyboardShortcut("f", modifiers: [.command, .shift])
        }
        CommandMenu("Channels") {
            Button("Add to / Remove from Favourites") { model.toggleFavorite() }
                .keyboardShortcut("d", modifiers: [.command])
                .disabled(model.currentChannel == nil)
            Button("Refresh Channels") { model.refreshChannels() }
                .keyboardShortcut("r", modifiers: [.command])
                .disabled(model.source == nil)
            Divider()
            ForEach(Array(AppSection.allCases.enumerated()), id: \.element) { index, section in
                Button(section.rawValue) { model.section = section }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: [.command])
            }
        }
    }
}
