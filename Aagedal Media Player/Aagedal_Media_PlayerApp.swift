// Aagedal Media Player
// Copyright © 2026 Truls Aagedal
// SPDX-License-Identifier: GPL-3.0-or-later

import Sparkle
import SwiftUI

struct IsMediaLoadedKey: FocusedValueKey {
    typealias Value = Bool
}

struct CanOpenPreviousFileKey: FocusedValueKey {
    typealias Value = Bool
}

struct CanOpenNextFileKey: FocusedValueKey {
    typealias Value = Bool
}

struct IsCompareModeActiveKey: FocusedValueKey {
    typealias Value = Bool
}

struct CanExportCompareReviewKey: FocusedValueKey {
    typealias Value = Bool
}

extension FocusedValues {
    var canExportCompareReview: Bool? {
        get { self[CanExportCompareReviewKey.self] }
        set { self[CanExportCompareReviewKey.self] = newValue }
    }

    var isMediaLoaded: Bool? {
        get { self[IsMediaLoadedKey.self] }
        set { self[IsMediaLoadedKey.self] = newValue }
    }

    var canOpenPreviousFile: Bool? {
        get { self[CanOpenPreviousFileKey.self] }
        set { self[CanOpenPreviousFileKey.self] = newValue }
    }

    var canOpenNextFile: Bool? {
        get { self[CanOpenNextFileKey.self] }
        set { self[CanOpenNextFileKey.self] = newValue }
    }

    var isCompareModeActive: Bool? {
        get { self[IsCompareModeActiveKey.self] }
        set { self[IsCompareModeActiveKey.self] = newValue }
    }
}

@main
struct Aagedal_Media_PlayerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @FocusedValue(\.isMediaLoaded) private var isMediaLoaded
    @FocusedValue(\.canOpenPreviousFile) private var canOpenPreviousFile
    @FocusedValue(\.canOpenNextFile) private var canOpenNextFile
    @FocusedValue(\.isCompareModeActive) private var isCompareModeActive
    @FocusedValue(\.canExportCompareReview) private var canExportCompareReview
    @AppStorage(AppSettings.allowMultipleWindows.key)
    private var allowMultipleWindows = AppSettings.allowMultipleWindows.defaultValue
    @AppStorage(AppSettings.syncPlaybackControls.key)
    private var syncPlaybackControls = AppSettings.syncPlaybackControls.defaultValue
    @ObservedObject private var cleanfeed = CleanfeedSession.shared

    /// Construct Sparkle eagerly so the updater attaches to the run loop
    /// before the first window appears. Inert for Homebrew installs and when
    /// SUFeedURL is unset — see `SparkleUpdater.isActive`.
    private let sparkleUpdater = SparkleUpdater.shared

    private var mediaLoaded: Bool { isMediaLoaded ?? false }

    var body: some Scene {
        WindowGroup(id: "player") {
            ContentView()
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 711, height: 400)
        .commands {
            if sparkleUpdater.isActive {
                CommandGroup(after: .appInfo) {
                    Button("Check for Updates\u{2026}") {
                        sparkleUpdater.controller.checkForUpdates(nil)
                    }
                }
            }
            CommandGroup(replacing: .newItem) {
                if allowMultipleWindows {
                    Button("New Window") {
                        WindowManager.shared.windowsToAllow += 1
                        WindowManager.shared.openNewWindow?()
                    }
                    .keyboardShortcut("n")
                }

                Button("Open\u{2026}") {
                    NotificationCenter.default.post(.openFilePicker)
                }
                .keyboardShortcut("o")

                Button("Add Comparison File…") {
                    NotificationCenter.default.post(.addComparisonFile)
                }
                .keyboardShortcut("o", modifiers: [.command, .option])
                .disabled(!mediaLoaded || isCompareModeActive == true)

                Button("Close Window") {
                    NSApp.keyWindow?.close()
                }
                .keyboardShortcut("w")

                Divider()

                RecentDocumentsMenu()

                Divider()

                Button("Previous File in Folder") {
                    NotificationCenter.default.post(.openPreviousFile)
                }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(!(canOpenPreviousFile ?? false))

                Button("Next File in Folder") {
                    NotificationCenter.default.post(.openNextFile)
                }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(!(canOpenNextFile ?? false))
            }
            CommandGroup(replacing: .saveItem) {
                Button(isCompareModeActive == true ? "Export Comparison Still" : "Save Screenshot") {
                    NotificationCenter.default.post(.captureScreenshot)
                }
                .keyboardShortcut("s")
                .disabled(!mediaLoaded)

                Button("Export Trim\u{2026}") {
                    NotificationCenter.default.post(.exportTrim)
                }
                .keyboardShortcut("e")
                .disabled(!mediaLoaded)
            }
            CommandGroup(after: .sidebar) {
                Button("Toggle Inspector") {
                    NotificationCenter.default.post(.toggleInspector)
                }
                .keyboardShortcut("i")
                .disabled(!mediaLoaded)

                Button("Cycle Timecode Display") {
                    NotificationCenter.default.post(.cycleTimecodeMode)
                }
                .keyboardShortcut("t", modifiers: [])
                .disabled(!mediaLoaded)

                Divider()

                Button("Video Scopes") {
                    NotificationCenter.default.post(.toggleScopes)
                }
                .keyboardShortcut("w", modifiers: [.command, .shift])
                .disabled(!mediaLoaded)

                Button("Toggle Parade") {
                    NotificationCenter.default.post(.toggleScopeParade)
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(!mediaLoaded)

                Button("Audio Waveform") {
                    NotificationCenter.default.post(.toggleAudioWaveform)
                }
                .keyboardShortcut("a", modifiers: [.command, .shift])
                .disabled(!mediaLoaded)

                Button("Live Audio Meter") {
                    NotificationCenter.default.post(.toggleLiveAudioMeter)
                }
                .keyboardShortcut("l", modifiers: [.command, .shift])
                .disabled(!mediaLoaded)

                Divider()

                Button(cleanfeed.isEnabled ? "Stop Cleanfeed Output" : "Cleanfeed Output") {
                    NotificationCenter.default.post(.toggleCleanfeed)
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(!cleanfeed.hasOutputDevice && !cleanfeed.isEnabled)

                Menu("Cleanfeed Device") {
                    if !cleanfeed.hasOutputDevice {
                        Text("No external output device or secondary display detected")
                    } else {
                        if !cleanfeed.availableDevices.isEmpty {
                            if !cleanfeed.availableDisplays.isEmpty {
                                Text("Hardware Output (CoreMediaIO)")
                            }
                            ForEach(cleanfeed.availableDevices) { device in
                                Button {
                                    cleanfeed.selectedDeviceUID = device.uid
                                } label: {
                                    if cleanfeed.resolvedTarget?.uid == device.uid {
                                        Label(device.name, systemImage: "checkmark")
                                    } else {
                                        Text(device.name)
                                    }
                                }
                            }
                        }

                        if !cleanfeed.availableDisplays.isEmpty {
                            if !cleanfeed.availableDevices.isEmpty {
                                Divider()
                                Text("Secondary Displays")
                            }
                            ForEach(cleanfeed.availableDisplays) { display in
                                Button {
                                    cleanfeed.selectedDeviceUID = display.uid
                                } label: {
                                    if cleanfeed.resolvedTarget?.uid == display.uid {
                                        Label(display.name, systemImage: "checkmark")
                                    } else {
                                        Text(display.name)
                                    }
                                }
                            }
                        }

                        if cleanfeed.resolvedTarget?.isDisplay == true {
                            let caps = cleanfeed.displayCapabilities
                            Divider()
                            Menu("Resolution") {
                                ForEach(caps.resolutionModes) { mode in
                                    Button {
                                        cleanfeed.displayResolutionMode = mode
                                    } label: {
                                        if caps.effectiveResolutionMode == mode {
                                            Label(mode.label, systemImage: "checkmark")
                                        } else {
                                            Text(mode.label)
                                        }
                                    }
                                }
                            }
                            Menu("Frame Rate") {
                                ForEach(caps.frameRateModes) { mode in
                                    Button {
                                        cleanfeed.displayFrameRateMode = mode
                                    } label: {
                                        if caps.effectiveFrameRateMode == mode {
                                            Label(mode.label, systemImage: "checkmark")
                                        } else {
                                            Text(mode.label)
                                        }
                                    }
                                }
                            }
                            Menu("Color Space") {
                                ForEach(caps.colorModes) { mode in
                                    Button {
                                        cleanfeed.displayColorMode = mode
                                    } label: {
                                        if caps.effectiveColorMode == mode {
                                            Label(mode.label, systemImage: "checkmark")
                                        } else {
                                            Text(mode.label)
                                        }
                                    }
                                }
                            }
                            if cleanfeed.resolvedTarget?.linkedCoreAudioDeviceUID != nil {
                                Divider()
                                Toggle("Route Audio to Output Device", isOn: Binding(
                                    get: { cleanfeed.routeAudioToDevice },
                                    set: { cleanfeed.routeAudioToDevice = $0 }
                                ))
                            }
                        } else {
                            let caps = cleanfeed.capabilities
                            Divider()
                            Menu("Resolution") {
                                ForEach(caps.resolutionModes) { mode in
                                    Button {
                                        cleanfeed.resolutionMode = mode
                                    } label: {
                                        if caps.effectiveResolutionMode == mode {
                                            Label(mode.label, systemImage: "checkmark")
                                        } else {
                                            Text(mode.label)
                                        }
                                    }
                                }
                            }
                            if caps.scanModes.count > 1 {
                                Menu("Scan Mode") {
                                    ForEach(caps.scanModes) { mode in
                                        Button {
                                            cleanfeed.scanMode = mode
                                        } label: {
                                            if caps.effectiveScanMode == mode {
                                                Label(mode.label, systemImage: "checkmark")
                                            } else {
                                                Text(mode.label)
                                            }
                                        }
                                    }
                                }
                            }
                            Menu("Frame Rate") {
                                ForEach(caps.frameRateModes) { mode in
                                    Button {
                                        cleanfeed.frameRateMode = mode
                                    } label: {
                                        if caps.effectiveFrameRateMode == mode {
                                            Label(mode.label, systemImage: "checkmark")
                                        } else {
                                            Text(mode.label)
                                        }
                                    }
                                }
                            }
                            if caps.colorModes.count > 1 {
                                Menu("Color Space") {
                                    ForEach(caps.colorModes) { mode in
                                        Button {
                                            cleanfeed.colorMode = mode
                                        } label: {
                                            if caps.effectiveColorMode == mode {
                                                Label(mode.label, systemImage: "checkmark")
                                            } else {
                                                Text(mode.label)
                                            }
                                        }
                                    }
                                }
                            }
                            Divider()
                            Toggle("Route Audio to Output Device", isOn: Binding(
                                get: { cleanfeed.routeAudioToDevice },
                                set: { cleanfeed.routeAudioToDevice = $0 }
                            ))
                            Toggle("Embed SMPTE Timecode", isOn: Binding(
                                get: { cleanfeed.embedSMPTETimecode },
                                set: { cleanfeed.embedSMPTETimecode = $0 }
                            ))
                        }

                        Divider()
                        Button(cleanfeed.isColorBarsActive ? "Stop Color Bars Test" : "Send Color Bars Test") {
                            cleanfeed.toggleColorBarsTest()
                        }
                    }
                    Divider()
                    Button("Refresh Output Devices") {
                        cleanfeed.refreshDevices()
                    }
                }
            }
            CommandMenu("Playback") {
                Button("Play / Pause") {
                    NotificationCenter.default.post(.togglePlayback)
                }
                .keyboardShortcut(.space, modifiers: [])
                .disabled(!mediaLoaded)

                Button("Mute / Unmute") {
                    NotificationCenter.default.post(.toggleMute)
                }
                .keyboardShortcut("m", modifiers: [])
                .disabled(!mediaLoaded)

                Button("Increase Volume") {
                    NotificationCenter.default.post(.adjustVolume(by: 5))
                }
                .keyboardShortcut(.upArrow, modifiers: [.control])
                .disabled(!mediaLoaded)

                Button("Decrease Volume") {
                    NotificationCenter.default.post(.adjustVolume(by: -5))
                }
                .keyboardShortcut(.downArrow, modifiers: [.control])
                .disabled(!mediaLoaded)

                Divider()

                Button("Reverse") {
                    NotificationCenter.default.post(.reverse)
                }
                .keyboardShortcut("j", modifiers: [])
                .disabled(!mediaLoaded)

                Button("Fast Forward") {
                    NotificationCenter.default.post(.fastForward)
                }
                .keyboardShortcut("l", modifiers: [])
                .disabled(!mediaLoaded)

                Divider()

                Button("Slow Forward") {
                    NotificationCenter.default.post(.slowForward)
                }
                .keyboardShortcut("l", modifiers: [.option])
                .disabled(!mediaLoaded)

                Button("Slow Reverse") {
                    NotificationCenter.default.post(.slowReverse)
                }
                .keyboardShortcut("j", modifiers: [.option])
                .disabled(!mediaLoaded)

                Divider()

                Button("Toggle Fullscreen") {
                    NotificationCenter.default.post(.toggleFullscreen)
                }
                .keyboardShortcut("f")
                .disabled(!mediaLoaded)

                Divider()

                Toggle("Sync Transport Commands Across Windows", isOn: $syncPlaybackControls)

                Button("Align Windows to Current Timecode Once") {
                    NotificationCenter.default.post(.syncTimecode)
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(!mediaLoaded)

                Divider()

                Button("Copy Timecode") {
                    NotificationCenter.default.post(.copyTimecode)
                }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(!mediaLoaded)

                Button("Paste Timecode") {
                    NotificationCenter.default.post(.pasteTimecode)
                }
                .keyboardShortcut("v", modifiers: [.command, .shift])
                .disabled(!mediaLoaded)

                Divider()

                Button("Reload Player") {
                    NotificationCenter.default.post(.reloadPlayer)
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!mediaLoaded)
            }
            CommandMenu("Review") {
                Button("Toggle Comparison Review") {
                    NotificationCenter.default.post(.toggleCompareReview)
                }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(isCompareModeActive != true)

                Divider()

                Button("New Review Note") {
                    NotificationCenter.default.post(.focusCompareReviewField(.newNote))
                }
                .keyboardShortcut("n", modifiers: [.command, .option])
                .disabled(isCompareModeActive != true)

                Button("Filter Review Notes") {
                    NotificationCenter.default.post(.focusCompareReviewField(.filter))
                }
                .keyboardShortcut("f", modifiers: [.command, .option])
                .disabled(isCompareModeActive != true)

                Divider()

                Menu("Export Review") {
                    Button("CSV Report…") {
                        NotificationCenter.default.post(.exportCompareReviewReport(.csv))
                    }
                    .keyboardShortcut("e", modifiers: [.command, .option])
                    Button("PDF Report…") {
                        NotificationCenter.default.post(.exportCompareReviewReport(.pdf))
                    }
                    Divider()
                    ForEach([CompareReviewReportFormat.resolveMarkersEDL, .premiereProXML, .finalCutProXML, .avidMarkersText], id: \.self) { format in
                        Button("\(format.label)…") {
                            NotificationCenter.default.post(.exportCompareReviewReport(format))
                        }
                    }
                }
                .disabled(canExportCompareReview != true)

                Divider()

                Button("Previous Review Note") {
                    NotificationCenter.default.post(.seekToCompareReviewNote(.previous))
                }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .control])
                .disabled(isCompareModeActive != true)

                Button("Next Review Note") {
                    NotificationCenter.default.post(.seekToCompareReviewNote(.next))
                }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .control])
                .disabled(isCompareModeActive != true)
            }
        }

        Settings {
            SettingsView()
        }
    }
}

// MARK: - Recent Documents Menu

/// Provides an "Open Recent" submenu using NSDocumentController's recent document URLs.
struct RecentDocumentsMenu: View {
    @State private var recentURLs: [URL] = []

    var body: some View {
        Menu("Open Recent") {
            ForEach(recentURLs, id: \.self) { url in
                Button(url.lastPathComponent) {
                    NotificationCenter.default.post(.openFile(url))
                }
            }

            if !recentURLs.isEmpty {
                Divider()
            }

            Button("Clear Menu") {
                NSDocumentController.shared.clearRecentDocuments(nil)
                recentURLs = []
            }
            .disabled(recentURLs.isEmpty)
        }
        .onAppear {
            recentURLs = NSDocumentController.shared.recentDocumentURLs
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            recentURLs = NSDocumentController.shared.recentDocumentURLs
        }
        .onReceive(NotificationCenter.default.appCommandPublisher) { notification in
            guard case .openFile = notification.appCommand else { return }
            // Refresh after a file is opened
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                recentURLs = NSDocumentController.shared.recentDocumentURLs
            }
        }
    }
}

// MARK: - App Delegate

class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        AppSettings.registerDefaults()
        UpdateChecker.shared.checkIfNeeded()
        SparkleUpdater.shared.presentFirstLaunchNoticeIfNeeded()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        WindowManager.shared.open(urls)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        CleanfeedSession.shared.shutdown()
    }
}
