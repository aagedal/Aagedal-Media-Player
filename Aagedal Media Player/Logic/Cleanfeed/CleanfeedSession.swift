// Aagedal Media Player
// Copyright © 2026 Truls Aagedal
// SPDX-License-Identifier: GPL-3.0-or-later
//
// App-wide coordinator for external cleanfeed output — supporting both OS-level
// CoreMediaIO broadcast hardware (SDI/HDMI via Blackmagic UltraStudio/DeckLink
// or any macOS CMIO sink device) and secondary macOS displays with automatic
// resolution and refresh-rate matching — paired with linked CoreAudio routing.

import AVFoundation
import Combine
import CoreAudioTypes
import CoreMedia
import CoreVideo
import Foundation
import Metal
import OSLog
import SwiftUI

// MARK: - Unified Cleanfeed Output Target

nonisolated enum CleanfeedOutputTarget: Sendable, Equatable, Identifiable {
    case cmio(CMIOOutputDevice)
    case display(SecondaryDisplayDevice)

    var id: String { uid }

    var uid: String {
        switch self {
        case .cmio(let device): device.uid
        case .display(let display): display.uid
        }
    }

    var name: String {
        switch self {
        case .cmio(let device): device.name
        case .display(let display): display.name
        }
    }

    var isCMIO: Bool {
        if case .cmio = self { return true }
        return false
    }

    var isDisplay: Bool {
        if case .display = self { return true }
        return false
    }

    var linkedCoreAudioDeviceUID: String? {
        switch self {
        case .cmio(let device): device.linkedCoreAudioDeviceUID
        case .display(let display): display.linkedCoreAudioDeviceUID
        }
    }
}

// MARK: - SMPTE Timecode Builder

nonisolated enum CleanfeedSMPTETime {
    static func make(
        playbackSeconds: Double,
        sourceStartTimecode: String?,
        sourceFrameRate: Double?,
        outputFrameRate: Double
    ) -> SMPTETime? {
        guard playbackSeconds.isFinite, playbackSeconds >= 0 else { return nil }
        let fps = (sourceFrameRate.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }) ?? outputFrameRate
        let dropFrame = sourceStartTimecode?.contains(";") == true
        let rate = TimecodeRate(frameRate: fps, dropFrame: dropFrame)

        let baseFrames: Int64
        if let startTC = sourceStartTimecode,
           let parsedStart = rate.frameCount(forTimecode: startTC) {
            baseFrames = parsedStart
        } else {
            baseFrames = 0
        }

        let offsetFrames = rate.frameCount(forSeconds: playbackSeconds) ?? 0
        let totalFrames = max(0, baseFrames + offsetFrames)
        let formatted = rate.timecode(forFrameCount: totalFrames)
        let parts = formatted.split(whereSeparator: { $0 == ":" || $0 == ";" })
        guard parts.count == 4,
              let h = Int16(parts[0]),
              let m = Int16(parts[1]),
              let s = Int16(parts[2]),
              let f = Int16(parts[3]) else { return nil }

        let smpteType = smpteTimeType(for: outputFrameRate, dropFrame: rate.isDropFrame)
        return SMPTETime(
            mSubframes: 0,
            mSubframeDivisor: 0,
            mCounter: UInt32(truncatingIfNeeded: totalFrames),
            mType: smpteType,
            mFlags: SMPTETimeFlags([.valid, .running]),
            mHours: h,
            mMinutes: m,
            mSeconds: s,
            mFrames: f
        )
    }

    static func smpteTimeType(for frameRate: Double, dropFrame: Bool) -> SMPTETimeType {
        if abs(frameRate - 23.976) < 0.015 { return .type2398 }
        if abs(frameRate - 24.0) < 0.015 { return .type24 }
        if abs(frameRate - 25.0) < 0.015 { return .type25 }
        if abs(frameRate - 29.97) < 0.015 { return dropFrame ? .type2997Drop : .type2997 }
        if abs(frameRate - 30.0) < 0.015 { return dropFrame ? .type30Drop : .type30 }
        if abs(frameRate - 50.0) < 0.015 { return .type50 }
        if abs(frameRate - 59.94) < 0.015 { return dropFrame ? .type5994Drop : .type5994 }
        if abs(frameRate - 60.0) < 0.015 { return .type60 }
        return .type25
    }
}

// MARK: - Cleanfeed Session Coordinator

@MainActor
final class CleanfeedSession: ObservableObject {
    static let shared = CleanfeedSession()

    private let logger = Logger(subsystem: "com.aagedal.MediaPlayer", category: "CleanfeedSession")

    // MARK: - Published State

    @Published private(set) var availableDevices: [CMIOOutputDevice] = []
    @Published private(set) var availableDisplays: [SecondaryDisplayDevice] = []
    @Published private(set) var isEnabled = false
    @Published private(set) var isStreaming = false
    @Published private(set) var isColorBarsActive = false
    @Published private(set) var activeTarget: CleanfeedOutputTarget?
    @Published private(set) var activeDevice: CMIOOutputDevice?
    @Published private(set) var activeSelection: CMIOOutputFormatSelection?
    @Published private(set) var activeNegotiatedFrameRate: Double?
    @Published private(set) var activeDisplay: SecondaryDisplayDevice?
    @Published private(set) var activeDisplaySelection: SecondaryDisplayModeSelection?
    @Published private(set) var activeDisplayMode: SecondaryDisplayMode?
    @Published private(set) var stats = CMIOCleanfeedStats()
    @Published private(set) var errorMessage: String?

    var selectedDeviceUID: String {
        get { UserDefaults.standard.value(for: AppSettings.cleanfeedDeviceUID) }
        set {
            UserDefaults.standard.set(newValue, for: AppSettings.cleanfeedDeviceUID)
            objectWillChange.send()
            reapplyOutputConfigurationIfActive()
        }
    }

    // MARK: - CoreMediaIO Signal Preferences

    var resolutionMode: CleanfeedResolutionMode {
        get {
            CleanfeedResolutionMode(rawValue: UserDefaults.standard.value(for: AppSettings.cleanfeedResolutionMode))
                ?? .hd1080
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, for: AppSettings.cleanfeedResolutionMode)
            objectWillChange.send()
            reapplyOutputConfigurationIfActive()
        }
    }

    var scanMode: CleanfeedScanMode {
        get {
            CleanfeedScanMode(rawValue: UserDefaults.standard.value(for: AppSettings.cleanfeedScanMode))
                ?? .progressive
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, for: AppSettings.cleanfeedScanMode)
            objectWillChange.send()
            reapplyOutputConfigurationIfActive()
        }
    }

    var frameRateMode: CleanfeedFrameRateMode {
        get {
            CleanfeedFrameRateMode(rawValue: UserDefaults.standard.value(for: AppSettings.cleanfeedFrameRateMode))
                ?? .matchMax30
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, for: AppSettings.cleanfeedFrameRateMode)
            objectWillChange.send()
            reapplyOutputConfigurationIfActive()
        }
    }

    var colorMode: CleanfeedColorMode {
        get {
            CleanfeedColorMode(rawValue: UserDefaults.standard.value(for: AppSettings.cleanfeedColorMode))
                ?? .sdr709
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, for: AppSettings.cleanfeedColorMode)
            objectWillChange.send()
            reapplyOutputConfigurationIfActive()
        }
    }

    var pixelFormatMode: CleanfeedPixelFormatMode {
        get {
            CleanfeedPixelFormatMode(rawValue: UserDefaults.standard.value(for: AppSettings.cleanfeedPixelFormatMode))
                ?? .auto
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, for: AppSettings.cleanfeedPixelFormatMode)
            objectWillChange.send()
            reapplyOutputConfigurationIfActive()
        }
    }

    // MARK: - Secondary Display Signal Preferences

    var displayResolutionMode: CleanfeedDisplayResolutionMode {
        get {
            CleanfeedDisplayResolutionMode(
                rawValue: UserDefaults.standard.value(for: AppSettings.cleanfeedDisplayResolutionMode)
            ) ?? .keepCurrent
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, for: AppSettings.cleanfeedDisplayResolutionMode)
            objectWillChange.send()
            reapplyOutputConfigurationIfActive()
        }
    }

    var displayFrameRateMode: CleanfeedDisplayFrameRateMode {
        get {
            CleanfeedDisplayFrameRateMode(
                rawValue: UserDefaults.standard.value(for: AppSettings.cleanfeedDisplayFrameRateMode)
            ) ?? .matchSource
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, for: AppSettings.cleanfeedDisplayFrameRateMode)
            objectWillChange.send()
            reapplyOutputConfigurationIfActive()
        }
    }

    var displayColorMode: CleanfeedDisplayColorMode {
        get {
            CleanfeedDisplayColorMode(
                rawValue: UserDefaults.standard.value(for: AppSettings.cleanfeedDisplayColorMode)
            ) ?? .auto
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, for: AppSettings.cleanfeedDisplayColorMode)
            objectWillChange.send()
            reapplyOutputConfigurationIfActive()
        }
    }

    private func reapplyOutputConfigurationIfActive() {
        if isColorBarsActive {
            startColorBarsTest()
        } else if isEnabled {
            reconfigurePipeline()
        }
    }

    var routeAudioToDevice: Bool {
        get { UserDefaults.standard.value(for: AppSettings.cleanfeedRouteAudio) }
        set {
            UserDefaults.standard.set(newValue, for: AppSettings.cleanfeedRouteAudio)
            objectWillChange.send()
            applyAudioRouting()
        }
    }

    var embedSMPTETimecode: Bool {
        get { UserDefaults.standard.value(for: AppSettings.cleanfeedEmbedTimecode) }
        set {
            UserDefaults.standard.set(newValue, for: AppSettings.cleanfeedEmbedTimecode)
            objectWillChange.send()
        }
    }

    // MARK: - Target Resolution & Capabilities

    var availableTargets: [CleanfeedOutputTarget] {
        availableDevices.map(CleanfeedOutputTarget.cmio)
            + availableDisplays.map(CleanfeedOutputTarget.display)
    }

    var resolvedTarget: CleanfeedOutputTarget? {
        if !selectedDeviceUID.isEmpty {
            if let cmio = availableDevices.first(where: { $0.uid == selectedDeviceUID }) {
                return .cmio(cmio)
            }
            if let display = availableDisplays.first(where: { $0.uid == selectedDeviceUID }) {
                return .display(display)
            }
        }
        if let firstCMIO = availableDevices.first {
            return .cmio(firstCMIO)
        }
        if let firstDisplay = availableDisplays.first {
            return .display(firstDisplay)
        }
        return nil
    }

    var resolvedTargetDevice: CMIOOutputDevice? {
        if case .cmio(let device) = resolvedTarget { return device }
        return nil
    }

    var resolvedTargetDisplay: SecondaryDisplayDevice? {
        if case .display(let display) = resolvedTarget { return display }
        return nil
    }

    /// Dynamically filtered output options supported by the currently selected
    /// CoreMediaIO device (e.g. never offers 4K or HDR on an HD-only SDR box).
    var capabilities: CMIOOutputCapabilities {
        CMIOOutputCapabilities.evaluate(
            device: resolvedTargetDevice,
            preferredResolution: resolutionMode,
            preferredScan: scanMode,
            preferredFrameRate: frameRateMode,
            preferredColor: colorMode,
            preferredPixelFormat: pixelFormatMode
        )
    }

    /// Dynamically filtered resolution, refresh rate, and color options
    /// supported by the currently selected secondary macOS display.
    var displayCapabilities: SecondaryDisplayCapabilities {
        SecondaryDisplayCapabilities.evaluate(
            display: resolvedTargetDisplay,
            preferredResolution: displayResolutionMode,
            preferredFrameRate: displayFrameRateMode,
            preferredColor: displayColorMode
        )
    }

    var effectiveResolutionMode: CleanfeedResolutionMode {
        capabilities.effectiveResolutionMode
    }

    var effectiveScanMode: CleanfeedScanMode {
        capabilities.effectiveScanMode
    }

    var effectiveFrameRateMode: CleanfeedFrameRateMode {
        capabilities.effectiveFrameRateMode
    }

    var effectiveColorMode: CleanfeedColorMode {
        capabilities.effectiveColorMode
    }

    var effectivePixelFormatMode: CleanfeedPixelFormatMode {
        capabilities.effectivePixelFormatMode
    }

    var hasOutputDevice: Bool {
        !availableTargets.isEmpty
    }

    var statusSummary: String {
        if let errorMessage {
            return errorMessage
        }
        if isColorBarsActive {
            if let device = activeDevice, let selection = activeSelection {
                return "Color Bars → \(device.name) (\(selection.summaryLabel(actualFrameRate: activeNegotiatedFrameRate)))"
            }
            if let display = activeDisplay, let selection = activeDisplaySelection {
                return "Color Bars → \(display.name) (\(selection.summaryLabel(actualMode: activeDisplayMode, supportsEDR: display.supportsEDR)))"
            }
        }
        if isStreaming {
            if let device = activeDevice, let selection = activeSelection {
                return "\(device.name) • \(selection.summaryLabel(actualFrameRate: activeNegotiatedFrameRate))"
            }
            if let display = activeDisplay, let selection = activeDisplaySelection {
                return "\(display.name) • \(selection.summaryLabel(actualMode: activeDisplayMode, supportsEDR: display.supportsEDR))"
            }
        }
        if isEnabled {
            if !hasOutputDevice {
                return "Waiting for output device"
            }
            return "Ready (no media loaded)"
        }
        return !hasOutputDevice ? "No external output device or secondary display detected" : "Off"
    }

    // MARK: - Internal State

    private let deviceMonitor = CMIOOutputDeviceMonitor()
    private let displayMonitor = SecondaryDisplayMonitor()
    private var monitorCancellable: AnyCancellable?
    private var displayMonitorCancellable: AnyCancellable?
    private weak var attachedController: PlayerController?
    private weak var audioRoutedController: PlayerController?
    private var controllerCancellable: AnyCancellable?

    // CoreMediaIO sink path
    private let sink = CMIOCleanfeedSink()
    private var activeSinkGeneration: UInt64 = 0
    private var converter: CMIOFrameConverter?

    // Secondary display path
    private let displayOutput = SecondaryDisplayOutputController()
    private var activeDisplayColorMode: CleanfeedDisplayColorMode?

    // Option A MPV follower (shared across CMIO and secondary displays)
    private var followerPlayer: MPVPlayer?
    private var cleanfeedLayer: CleanfeedMetalLayer?
    private var syncTimer: Timer?
    private var clockTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var activeSource: SourceIdentity?
    private var activeEdition: Int?
    private var wasPlaying: Bool?
    private var nominalRate: Float?
    private var baseRate: Float?
    private var looping: Bool?
    private var mirroredDeinterlace: DeinterlaceMode?
    private var mirroredPictureAdjustments: VideoPictureAdjustments?
    private var lastCorrection: TimeInterval = -.infinity
    private var lastPausedSeekTarget: TimeInterval?
    private var needsAlignment = true

    // AVPlayer (ProRes RAW) video output capture (CMIO path)
    private var avVideoOutput: AVPlayerItemVideoOutput?
    private weak var avOutputItem: AVPlayerItem?
    private var avCaptureTimer: Timer?
    private var lastAVCapturedTime: CMTime = .invalid

    // Color bars generator (CMIO path)
    private var colorBarsTimer: Timer?
    private var colorBarsFrameIndex = 0

    // Latest playback metadata snapshot for nonisolated texture callback timecode
    private struct TimecodeContext: Sendable {
        var playbackSeconds: Double = 0
        var sourceStartTimecode: String?
        var sourceFrameRate: Double?
        var outputFrameRate: Double = 25
        var embedTimecode: Bool = true
    }

    private let timecodeContextLock = OSAllocatedUnfairLock(initialState: TimecodeContext())

    private struct SourceIdentity: Equatable {
        let preparationID: Int
        let backend: PlaybackBackend?
        let backendID: ObjectIdentifier?
        let url: URL
    }

    // MARK: - Init

    private init() {
        availableDevices = deviceMonitor.devices
        availableDisplays = displayMonitor.displays
        monitorCancellable = deviceMonitor.$devices.sink { [weak self] devices in
            self?.handleDevicesChanged(devices)
        }
        displayMonitorCancellable = displayMonitor.$displays.sink { [weak self] displays in
            self?.handleDisplaysChanged(displays)
        }
        sink.onStatsUpdated = { [weak self] updatedStats in
            Task { @MainActor [weak self] in
                self?.stats = updatedStats
            }
        }
        displayOutput.onDrawableSizeChanged = { [weak self] size in
            self?.followerPlayer?.updateSurfaceSize(size)
        }
    }

    // MARK: - Public Controls

    func refreshDevices() {
        deviceMonitor.refresh()
        displayMonitor.refresh()
    }

    func toggleEnabled(for controller: PlayerController? = nil) {
        if let controller {
            attach(controller: controller)
        }
        setEnabled(!isEnabled)
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        if enabled {
            stopColorBarsTest()
            isEnabled = true
            errorMessage = nil
            reconfigurePipeline()
        } else {
            isEnabled = false
            errorMessage = nil
            teardownPipeline()
        }
    }

    func toggleColorBarsTest() {
        if isColorBarsActive {
            stopColorBarsTest()
        } else {
            startColorBarsTest()
        }
    }

    func startColorBarsTest() {
        teardownPipeline()
        isEnabled = false
        errorMessage = nil

        guard let target = resolvedTarget else {
            errorMessage = "No external output device or secondary display is connected."
            return
        }

        switch target {
        case .cmio(let device):
            startCMIOColorBarsTest(device: device)
        case .display(let display):
            startDisplayColorBarsTest(display: display)
        }
    }

    private func startCMIOColorBarsTest(device: CMIOOutputDevice) {
        let testSource = CMIOOutputSourceDescriptor(
            width: 1920,
            height: 1080,
            frameRate: 25.0,
            bitDepth: 8,
            colorPrimaries: "bt709",
            colorTransfer: "bt709"
        )
        let caps = CMIOOutputCapabilities.evaluate(
            device: device,
            preferredResolution: resolutionMode,
            preferredScan: scanMode,
            preferredFrameRate: frameRateMode,
            preferredColor: colorMode,
            preferredPixelFormat: pixelFormatMode
        )
        guard let selection = CMIOOutputFormatSelector.select(
            device: device,
            source: testSource,
            resolutionMode: caps.effectiveResolutionMode,
            scanMode: caps.effectiveScanMode,
            frameRateMode: caps.effectiveFrameRateMode,
            colorMode: caps.effectiveColorMode,
            pixelFormatMode: caps.effectivePixelFormatMode
        ) else {
            errorMessage = "No supported output format found on \(device.name)."
            return
        }
        guard let conv = CMIOFrameConverter(
            width: selection.format.width,
            height: selection.format.height,
            pixelFormat: selection.format.pixelFormat,
            colorSpace: selection.colorSpace
        ) else {
            errorMessage = "Failed to initialize frame converter."
            return
        }

        let initialBars = conv.makeColorBarsPixelBuffer(frameIndex: 0) ?? conv.makeBlackPixelBuffer()
        let startResult: CMIOCleanfeedStartResult
        do {
            startResult = try sink.start(device: device, selection: selection, initialFrame: initialBars)
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        converter = conv
        activeTarget = .cmio(device)
        activeDevice = device
        activeSelection = selection
        activeNegotiatedFrameRate = startResult.negotiatedFrameRate
        activeSinkGeneration = startResult.generation
        isColorBarsActive = true
        isStreaming = true
        colorBarsFrameIndex = 1

        let interval = 1.0 / max(startResult.negotiatedFrameRate, 1.0)
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.emitNextColorBarsFrame()
            }
        }
        colorBarsTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func startDisplayColorBarsTest(display: SecondaryDisplayDevice) {
        let caps = SecondaryDisplayCapabilities.evaluate(
            display: display,
            preferredResolution: displayResolutionMode,
            preferredFrameRate: displayFrameRateMode,
            preferredColor: displayColorMode
        )
        let testSource = CMIOOutputSourceDescriptor(
            width: 1920,
            height: 1080,
            frameRate: 25.0,
            bitDepth: 8,
            colorPrimaries: "bt709",
            colorTransfer: "bt709"
        )
        guard let selection = SecondaryDisplayModeSelector.select(
            display: display,
            source: testSource,
            resolutionMode: caps.effectiveResolutionMode,
            frameRateMode: caps.effectiveFrameRateMode,
            colorMode: caps.effectiveColorMode,
            baselineMode: displayOutput.baselineMode(for: display.displayID)
        ) else {
            errorMessage = "No supported display mode found on \(display.name)."
            return
        }

        let actualMode: SecondaryDisplayMode
        do {
            actualMode = try displayOutput.start(display: display, selection: selection)
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        displayOutput.showColorBars(width: actualMode.pixelWidth, height: actualMode.pixelHeight)
        activeTarget = .display(display)
        activeDisplay = display
        activeDisplaySelection = selection
        activeDisplayMode = actualMode
        activeDisplayColorMode = selection.colorMode
        isColorBarsActive = true
        isStreaming = true
    }

    func stopColorBarsTest() {
        guard isColorBarsActive else { return }
        colorBarsTimer?.invalidate()
        colorBarsTimer = nil
        isColorBarsActive = false
        teardownPipeline()
    }

    func attach(controller: PlayerController) {
        if attachedController === controller {
            if isEnabled { synchronize() }
            return
        }

        restoreAudioRouting()
        attachedController = controller
        controllerCancellable = controller.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isEnabled else { return }
                self.synchronize()
            }
        }

        if isEnabled {
            reconfigurePipeline()
        }
    }

    func detach(controller: PlayerController) {
        guard attachedController === controller else { return }
        restoreAudioRouting()
        controllerCancellable = nil
        attachedController = nil
        if isEnabled {
            teardownPipeline()
        }
    }

    func shutdown() {
        stopColorBarsTest()
        isEnabled = false
        restoreAudioRouting()
        teardownPipeline()
        controllerCancellable = nil
        attachedController = nil
    }

    // MARK: - Device & Display Hot-Plug

    private func handleDevicesChanged(_ devices: [CMIOOutputDevice]) {
        availableDevices = devices
        if let active = activeDevice, !devices.contains(where: { $0.uid == active.uid }) {
            logger.warning("Active cleanfeed device disconnected: \(active.name)")
            if isColorBarsActive {
                stopColorBarsTest()
            } else {
                teardownPipeline()
                if isEnabled {
                    errorMessage = "\(active.name) was disconnected."
                }
            }
        } else if isEnabled, !isStreaming, hasOutputDevice {
            errorMessage = nil
            reconfigurePipeline()
        }
    }

    private func handleDisplaysChanged(_ displays: [SecondaryDisplayDevice]) {
        availableDisplays = displays
        if let active = activeDisplay {
            if let refreshed = displays.first(where: { $0.displayID == active.displayID }) {
                // Keep live display metadata (e.g. EDR status / modes) fresh after
                // our own display mode switches without tearing down playback.
                activeDisplay = refreshed
                activeTarget = .display(refreshed)
            } else {
                logger.warning("Active cleanfeed secondary display disconnected: \(active.name)")
                if isColorBarsActive {
                    stopColorBarsTest()
                } else {
                    teardownPipeline()
                    if isEnabled {
                        errorMessage = "\(active.name) was disconnected."
                    }
                }
            }
        } else if isEnabled, !isStreaming, hasOutputDevice {
            errorMessage = nil
            reconfigurePipeline()
        }
    }

    // MARK: - Pipeline Lifecycle

    private func reconfigurePipeline() {
        guard isEnabled else { return }
        stopColorBarsTest()

        guard let target = resolvedTarget else {
            teardownPipeline()
            errorMessage = "No external output device or secondary display is connected."
            return
        }

        guard let controller = attachedController,
              controller.isReady,
              let mediaItem = controller.mediaItem,
              mediaItem.presentationKind != .audioOnly else {
            teardownPipeline()
            return
        }

        let sourceDescriptor = CMIOOutputSourceDescriptor.from(
            metadata: mediaItem.metadata,
            fallbackSize: controller.videoSourceSize
        )

        switch target {
        case .cmio(let device):
            reconfigureCMIOPipeline(device: device, sourceDescriptor: sourceDescriptor)
        case .display(let display):
            reconfigureDisplayPipeline(display: display, sourceDescriptor: sourceDescriptor)
        }
    }

    private func reconfigureCMIOPipeline(
        device: CMIOOutputDevice,
        sourceDescriptor: CMIOOutputSourceDescriptor
    ) {
        let caps = CMIOOutputCapabilities.evaluate(
            device: device,
            preferredResolution: resolutionMode,
            preferredScan: scanMode,
            preferredFrameRate: frameRateMode,
            preferredColor: colorMode,
            preferredPixelFormat: pixelFormatMode
        )
        guard let selection = CMIOOutputFormatSelector.select(
            device: device,
            source: sourceDescriptor,
            resolutionMode: caps.effectiveResolutionMode,
            scanMode: caps.effectiveScanMode,
            frameRateMode: caps.effectiveFrameRateMode,
            colorMode: caps.effectiveColorMode,
            pixelFormatMode: caps.effectivePixelFormatMode
        ) else {
            teardownPipeline()
            errorMessage = "No supported output format found on \(device.name)."
            return
        }

        let needsSinkRestart = activeDevice?.uid != device.uid
            || activeSelection != selection
            || activeDisplay != nil
            || !isStreaming

        if needsSinkRestart {
            teardownPipeline()
            guard let conv = CMIOFrameConverter(
                width: selection.format.width,
                height: selection.format.height,
                pixelFormat: selection.format.pixelFormat,
                colorSpace: selection.colorSpace
            ) else {
                errorMessage = "Failed to initialize cleanfeed GPU converter."
                return
            }

            let blackFrame = conv.makeBlackPixelBuffer()
            let startResult: CMIOCleanfeedStartResult
            do {
                startResult = try sink.start(device: device, selection: selection, initialFrame: blackFrame)
            } catch {
                errorMessage = error.localizedDescription
                return
            }

            converter = conv
            activeTarget = .cmio(device)
            activeDevice = device
            activeSelection = selection
            activeNegotiatedFrameRate = startResult.negotiatedFrameRate
            activeSinkGeneration = startResult.generation
            isStreaming = true
            errorMessage = nil
        }

        applyAudioRouting()
        startSyncTimer()
        synchronize()
    }

    private func reconfigureDisplayPipeline(
        display: SecondaryDisplayDevice,
        sourceDescriptor: CMIOOutputSourceDescriptor
    ) {
        let caps = SecondaryDisplayCapabilities.evaluate(
            display: display,
            preferredResolution: displayResolutionMode,
            preferredFrameRate: displayFrameRateMode,
            preferredColor: displayColorMode
        )
        guard let selection = SecondaryDisplayModeSelector.select(
            display: display,
            source: sourceDescriptor,
            resolutionMode: caps.effectiveResolutionMode,
            frameRateMode: caps.effectiveFrameRateMode,
            colorMode: caps.effectiveColorMode,
            baselineMode: displayOutput.baselineMode(for: display.displayID)
        ) else {
            teardownPipeline()
            errorMessage = "No supported display mode found on \(display.name)."
            return
        }

        let switchingFromDifferentTarget = activeDevice != nil
            || (activeDisplay != nil && activeDisplay?.displayID != display.displayID)
        if switchingFromDifferentTarget {
            teardownPipeline()
        }

        let needsDisplayConfigure = !isStreaming
            || activeDisplay?.displayID != display.displayID
            || activeDisplaySelection.map({ !$0.isEquivalentOutput(to: selection) }) ?? true

        if needsDisplayConfigure {
            let colorChanged = activeDisplayColorMode != nil && activeDisplayColorMode != selection.colorMode
            if colorChanged {
                // Color mode changes mpv's target-prim/target-trc/target-colorspace-hint
                // options, which are fixed at mpv initialization.
                destroyMPVFollower()
            }

            let actualMode: SecondaryDisplayMode
            do {
                actualMode = try displayOutput.start(display: display, selection: selection)
            } catch {
                teardownPipeline()
                errorMessage = error.localizedDescription
                return
            }

            activeTarget = .display(display)
            activeDisplay = display
            activeDisplaySelection = selection
            activeDisplayMode = actualMode
            activeDisplayColorMode = selection.colorMode
            isStreaming = true
            errorMessage = nil
        }

        applyAudioRouting()
        startSyncTimer()
        synchronize()
    }

    private func teardownPipeline() {
        generation &+= 1
        colorBarsTimer?.invalidate()
        colorBarsTimer = nil
        syncTimer?.invalidate()
        syncTimer = nil
        clockTask?.cancel()
        clockTask = nil

        destroyMPVFollower()
        detachAVVideoOutput()
        sink.stop()
        displayOutput.stop()
        restoreAudioRouting()

        converter = nil
        activeTarget = nil
        activeDevice = nil
        activeSelection = nil
        activeNegotiatedFrameRate = nil
        activeSinkGeneration = 0
        activeDisplay = nil
        activeDisplaySelection = nil
        activeDisplayMode = nil
        activeDisplayColorMode = nil
        activeSource = nil
        activeEdition = nil
        isStreaming = false
        stats = CMIOCleanfeedStats()
    }

    // MARK: - Synchronization (MPV Option A Follower & AVPlayer)

    private func startSyncTimer() {
        guard syncTimer == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.synchronize()
            }
        }
        syncTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func synchronize() {
        guard isEnabled, !isColorBarsActive else { return }
        guard let controller = attachedController else {
            teardownPipeline()
            return
        }

        guard controller.isReady,
              let mediaItem = controller.mediaItem,
              mediaItem.presentationKind != .audioOnly else {
            if isStreaming {
                destroyMPVFollower()
                detachAVVideoOutput()
                activeSource = nil
                activeEdition = nil
                if activeDevice != nil, let black = converter?.makeBlackPixelBuffer() {
                    sink.submitFrame(black, smpteTime: nil, generation: activeSinkGeneration)
                } else if activeDisplay != nil {
                    displayOutput.showBlack()
                }
            }
            return
        }

        // If output wasn't started yet (e.g. file just finished preparing), start now.
        if !isStreaming {
            reconfigurePipeline()
            return
        }

        // Check if file format requires renegotiating the output resolution/rate/color mode.
        let sourceDescriptor = CMIOOutputSourceDescriptor.from(
            metadata: mediaItem.metadata,
            fallbackSize: controller.videoSourceSize
        )

        if let device = activeDevice {
            let caps = CMIOOutputCapabilities.evaluate(
                device: device,
                preferredResolution: resolutionMode,
                preferredScan: scanMode,
                preferredFrameRate: frameRateMode,
                preferredColor: colorMode,
                preferredPixelFormat: pixelFormatMode
            )
            if let desiredSelection = CMIOOutputFormatSelector.select(
                device: device,
                source: sourceDescriptor,
                resolutionMode: caps.effectiveResolutionMode,
                scanMode: caps.effectiveScanMode,
                frameRateMode: caps.effectiveFrameRateMode,
                colorMode: caps.effectiveColorMode,
                pixelFormatMode: caps.effectivePixelFormatMode
            ), desiredSelection != activeSelection {
                reconfigurePipeline()
                return
            }

            // Update timecode snapshot for incoming CMIO frames.
            let outputFPS = activeNegotiatedFrameRate ?? activeSelection?.frameRate ?? 25.0
            let playbackTime = controller.currentPlaybackTime
            let sourceTC = mediaItem.metadata?.timecode
            let sourceFPS = mediaItem.metadata?.primaryVideoStream?.frameRate?.value
            let shouldEmbedTC = embedSMPTETimecode
            timecodeContextLock.withLock {
                $0.playbackSeconds = playbackTime
                $0.sourceStartTimecode = sourceTC
                $0.sourceFrameRate = sourceFPS
                $0.outputFrameRate = outputFPS
                $0.embedTimecode = shouldEmbedTC
            }
        } else if let display = activeDisplay {
            let caps = SecondaryDisplayCapabilities.evaluate(
                display: display,
                preferredResolution: displayResolutionMode,
                preferredFrameRate: displayFrameRateMode,
                preferredColor: displayColorMode
            )
            if let desiredSelection = SecondaryDisplayModeSelector.select(
                display: display,
                source: sourceDescriptor,
                resolutionMode: caps.effectiveResolutionMode,
                frameRateMode: caps.effectiveFrameRateMode,
                colorMode: caps.effectiveColorMode,
                baselineMode: displayOutput.baselineMode(for: display.displayID)
            ) {
                if activeDisplaySelection.map({ !$0.isEquivalentOutput(to: desiredSelection) }) ?? true {
                    reconfigurePipeline()
                    return
                } else if activeDisplaySelection != desiredSelection {
                    // Same physical mode and color space, e.g. switching between
                    // 24 fps and 30 fps on a 120 Hz display: keep status label fresh
                    // without triggering a mode switch.
                    activeDisplaySelection = desiredSelection
                }
            }
        }

        let backendID: ObjectIdentifier? = controller.useMPV
            ? controller.mpvPlayer.map(ObjectIdentifier.init)
            : controller.player.map(ObjectIdentifier.init)
        let latestSource = SourceIdentity(
            preparationID: controller.preparationID,
            backend: controller.playbackBackend,
            backendID: backendID,
            url: mediaItem.url
        )

        if latestSource != activeSource {
            destroyMPVFollower()
            detachAVVideoOutput()
            activeSource = latestSource
            activeEdition = nil
            applyAudioRouting()
        }

        if controller.useMPV {
            synchronizeMPVFollower(controller: controller, url: mediaItem.url)
        } else {
            synchronizeAVPlayer(controller: controller)
        }
    }

    // MARK: - Option A: Dedicated MPV Cleanfeed Follower

    private func synchronizeMPVFollower(controller: PlayerController, url: URL) {
        guard let primary = controller.mpvPlayer else { return }

        let outputProgressive: Bool
        if let selection = activeSelection {
            outputProgressive = selection.format.isProgressive
        } else if activeDisplaySelection != nil {
            outputProgressive = true
        } else {
            return
        }

        if let currentEdition = controller.currentEditionID, currentEdition != activeEdition {
            activeEdition = currentEdition
            if followerPlayer != nil {
                destroyMPVFollower()
            }
        }

        if followerPlayer == nil {
            let targetLayer: MPVMetalLayer
            let followerColorSpace: CleanfeedColorSpace?

            if let selection = activeSelection, let converter {
                let layer = CleanfeedMetalLayer()
                let outputSize = CGSize(width: selection.format.width, height: selection.format.height)
                layer.frame = CGRect(origin: .zero, size: outputSize)
                layer.drawableSize = outputSize

                let sinkRef = sink
                let sinkGen = activeSinkGeneration
                let tcLock = timecodeContextLock
                layer.onDrawablePresented = { drawable, isLinearEDR in
                    let tc = tcLock.withLock { ctx -> SMPTETime? in
                        guard ctx.embedTimecode else { return nil }
                        return CleanfeedSMPTETime.make(
                            playbackSeconds: ctx.playbackSeconds,
                            sourceStartTimecode: ctx.sourceStartTimecode,
                            sourceFrameRate: ctx.sourceFrameRate,
                            outputFrameRate: ctx.outputFrameRate
                        )
                    }
                    converter.convertTexture(
                        drawable.texture,
                        sourceIsLinearEDR: isLinearEDR,
                        retainedToken: drawable
                    ) { pixelBuffer in
                        guard let pixelBuffer else { return }
                        sinkRef.submitFrame(pixelBuffer, smpteTime: tc, generation: sinkGen)
                    }
                }
                cleanfeedLayer = layer
                targetLayer = layer
                followerColorSpace = selection.colorSpace
            } else if let display = activeDisplay, let displaySelection = activeDisplaySelection {
                let allowsEDR = displaySelection.colorMode == .auto && display.supportsEDR
                guard let layer = displayOutput.prepareMPVLayer(allowsEDR: allowsEDR) else { return }
                targetLayer = layer
                followerColorSpace = displaySelection.colorMode == .sdr709 ? .rec709 : nil
            } else {
                return
            }

            let effectiveDeinterlace = cleanfeedDeinterlaceMode(for: controller, outputProgressive: outputProgressive)
            let child = primary.makeCleanfeedPlayer(colorSpace: followerColorSpace)
            child.setLooping(controller.mediaItem?.loopPlayback ?? false)
            child.setDeinterlace(effectiveDeinterlace)
            child.setPictureAdjustments(controller.pictureAdjustments)
            mirroredDeinterlace = effectiveDeinterlace
            mirroredPictureAdjustments = controller.pictureAdjustments

            followerPlayer = child
            child.attachDrawable(targetLayer)
            child.load(
                url: url,
                startTime: max(0, controller.currentPlaybackTime),
                autostart: false,
                edition: activeEdition
            )
            return
        }

        guard let child = followerPlayer else { return }
        if let childError = child.error {
            logger.error("Cleanfeed MPV follower error: \(childError)")
            errorMessage = "Cleanfeed decoder error: \(childError)"
            destroyMPVFollower()
            return
        }
        guard child.isFileLoaded else { return }

        // Mirror live presentation settings (deinterlace & picture adjustments).
        let desiredDeinterlace = cleanfeedDeinterlaceMode(for: controller, outputProgressive: outputProgressive)
        if mirroredDeinterlace != desiredDeinterlace {
            child.setDeinterlace(desiredDeinterlace)
            mirroredDeinterlace = desiredDeinterlace
        }
        if mirroredPictureAdjustments != controller.pictureAdjustments {
            child.setPictureAdjustments(controller.pictureAdjustments)
            mirroredPictureAdjustments = controller.pictureAdjustments
        }

        let loop = controller.mediaItem?.loopPlayback ?? false
        if looping != loop {
            child.setLooping(loop)
            looping = loop
        }

        // Reverse playback: follow by seeking to primary position cleanly.
        if controller.isReversing {
            if wasPlaying == true { child.pause() }
            wasPlaying = false
            needsAlignment = true
            let primaryTime = max(0, controller.currentPlaybackTime)
            if lastPausedSeekTarget.map({ abs($0 - primaryTime) > 0.01 }) ?? true {
                child.seek(to: primaryTime)
                lastPausedSeekTarget = primaryTime
            }
            return
        }

        let playing = controller.isPlaying && controller.currentPlaybackSpeed > 0
        let nominal = max(0.01, abs(controller.currentPlaybackSpeed))
        let rate = primary.rate
        let transportChanged = playing != wasPlaying || nominal != nominalRate

        if transportChanged {
            needsAlignment = true
            child.rate = rate
            if playing {
                child.play()
                lastPausedSeekTarget = nil
            } else {
                child.pause()
            }
            wasPlaying = playing
            nominalRate = nominal
        } else if rate != baseRate {
            child.rate = rate
        }
        baseRate = rate

        if playing && !child.isPlaying && !child.isBusy {
            child.play()
        } else if !playing && child.isPlaying {
            child.pause()
        }

        // When paused, immediately mirror scrubbing or frame-stepped positions.
        if !playing {
            let primaryTime = max(0, controller.currentPlaybackTime)
            let frameStep = 1.0 / max(controller.mediaItem?.metadata?.primaryVideoStream?.frameRate?.value ?? 25.0, 1.0)
            if lastPausedSeekTarget.map({ abs($0 - primaryTime) > frameStep * 0.35 }) ?? true {
                child.seek(to: primaryTime)
                lastPausedSeekTarget = primaryTime
                needsAlignment = false
                return
            }
        }

        // Clock-drift correction during continuous playback (mirrors LiveLoupeSession).
        guard clockTask == nil else { return }
        let currentGen = generation
        let loopDuration: TimeInterval? = loop ? primary.duration : nil
        let policy = CompareDriftPolicy(
            primaryFrameRate: controller.mediaItem?.metadata?.primaryVideoStream?.frameRate?.value
        )
        let currentSource = activeSource

        clockTask = Task { [weak self] in
            let sample = await Task.detached(priority: .userInitiated) {
                LiveLoupeClock.sample(
                    readPrimary: { primary.playbackTimeSnapshot() ?? .nan },
                    readSecondary: { child.playbackTimeSnapshot() ?? .nan },
                    loopDuration: loopDuration
                )
            }.value
            guard let self,
                  !Task.isCancelled,
                  self.isEnabled,
                  self.generation == currentGen,
                  self.followerPlayer === child,
                  self.activeSource == currentSource else { return }
            self.clockTask = nil
            guard self.wasPlaying == playing, self.baseRate == rate, primary.rate == rate else {
                self.synchronize()
                return
            }
            guard let sample else { return }

            let now = ProcessInfo.processInfo.systemUptime
            let canCorrect = now - self.lastCorrection >= CompareDriftPolicy.correctionCooldown
            let hardThreshold = max(0.25, policy.frameDuration * 8)

            if canCorrect && (self.needsAlignment || sample.effectiveDrift > hardThreshold
                || (!playing && sample.effectiveDrift > policy.correctionThreshold)) {
                child.seek(to: max(0, sample.primaryTime))
                child.rate = rate
                if playing { child.play() }
                self.lastCorrection = now
                self.needsAlignment = false
            } else if playing, !self.needsAlignment, canCorrect {
                let correction = sample.effectiveDrift > policy.correctionThreshold
                    ? min(max(sample.signedDrift * CompareDriftPolicy.rateCorrectionGain, -0.05), 0.05)
                    : 0
                let nudged = rate * Float(1 - correction)
                if abs(child.rate - nudged) > 0.001 {
                    child.rate = nudged
                }
            }
        }
    }

    /// Preserves native interlaced fields when outputting interlaced (e.g. 1080i50)
    /// from an interlaced source unless the user explicitly forced deinterlacing.
    private func cleanfeedDeinterlaceMode(
        for controller: PlayerController,
        outputProgressive: Bool
    ) -> DeinterlaceMode {
        if !outputProgressive,
           controller.deinterlaceMode == .auto,
           controller.mediaItem?.metadata?.videoStreams.first?.isInterlaced == true {
            return .off
        }
        return controller.deinterlaceMode
    }

    private func destroyMPVFollower() {
        generation &+= 1
        clockTask?.cancel()
        clockTask = nil
        cleanfeedLayer?.onDrawablePresented = nil
        followerPlayer?.destroy()
        followerPlayer = nil
        cleanfeedLayer = nil
        if activeDisplay != nil {
            displayOutput.clearMPVLayer()
        }
        wasPlaying = nil
        nominalRate = nil
        baseRate = nil
        looping = nil
        mirroredDeinterlace = nil
        mirroredPictureAdjustments = nil
        lastCorrection = -.infinity
        lastPausedSeekTarget = nil
        needsAlignment = true
    }

    // MARK: - AVPlayer (ProRes RAW) Path

    private func synchronizeAVPlayer(controller: PlayerController) {
        guard let avPlayer = controller.player else {
            detachAVVideoOutput()
            if activeDisplay != nil {
                displayOutput.showBlack()
            }
            return
        }

        // Secondary display path: present directly via AVPlayerLayer (zero copy).
        if activeDisplay != nil {
            displayOutput.showAVPlayer(avPlayer)
            return
        }

        guard let item = avPlayer.currentItem,
              let selection = activeSelection else {
            detachAVVideoOutput()
            return
        }

        if avOutputItem !== item || avVideoOutput == nil {
            detachAVVideoOutput()
            let pixelFormat: OSType = selection.colorSpace.isHDR
                ? kCVPixelFormatType_64RGBAHalf
                : kCVPixelFormatType_32BGRA
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: Int(pixelFormat),
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: String](),
            ])
            output.suppressesPlayerRendering = false
            item.add(output)
            avVideoOutput = output
            avOutputItem = item
            lastAVCapturedTime = .invalid

            let interval = 1.0 / max(activeNegotiatedFrameRate ?? selection.frameRate, 24.0)
            let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.pullAVPlayerFrame()
                }
            }
            avCaptureTimer = timer
            RunLoop.main.add(timer, forMode: .common)
            pullAVPlayerFrame(force: true)
        }
    }

    private func pullAVPlayerFrame(force: Bool = false) {
        guard isEnabled,
              !isColorBarsActive,
              let output = avVideoOutput,
              let converter else { return }

        let hostTime = CACurrentMediaTime()
        let itemTime = output.itemTime(forHostTime: hostTime)
        guard itemTime.isValid else { return }

        let shouldPull = force
            || output.hasNewPixelBuffer(forItemTime: itemTime)
            || (!lastAVCapturedTime.isValid)
            || (abs(CMTimeGetSeconds(CMTimeSubtract(itemTime, lastAVCapturedTime))) > 0.001)
        guard shouldPull else { return }

        var displayTime = CMTime.invalid
        guard let sourceBuffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: &displayTime),
              let converted = converter.convertPixelBuffer(sourceBuffer) else { return }

        let resolvedSeconds: Double? = displayTime.isValid ? CMTimeGetSeconds(displayTime) : nil
        lastAVCapturedTime = displayTime.isValid ? displayTime : itemTime
        let smpte: SMPTETime? = timecodeContextLock.withLock { ctx in
            guard ctx.embedTimecode else { return nil }
            let seconds = resolvedSeconds ?? ctx.playbackSeconds
            return CleanfeedSMPTETime.make(
                playbackSeconds: max(0, seconds),
                sourceStartTimecode: ctx.sourceStartTimecode,
                sourceFrameRate: ctx.sourceFrameRate,
                outputFrameRate: ctx.outputFrameRate
            )
        }
        sink.submitFrame(converted, smpteTime: smpte, generation: activeSinkGeneration)
    }

    private func detachAVVideoOutput() {
        avCaptureTimer?.invalidate()
        avCaptureTimer = nil
        if let output = avVideoOutput, let item = avOutputItem {
            item.remove(output)
        }
        avVideoOutput = nil
        avOutputItem = nil
        lastAVCapturedTime = .invalid
    }

    // MARK: - Audio Routing

    private func applyAudioRouting() {
        guard let controller = attachedController else {
            restoreAudioRouting()
            return
        }
        if audioRoutedController !== controller {
            restoreAudioRouting()
        }

        if isEnabled,
           isStreaming,
           routeAudioToDevice,
           let audioUID = activeTarget?.linkedCoreAudioDeviceUID {
            controller.setAudioOutputDevice(coreAudioUID: audioUID)
            audioRoutedController = controller
        } else {
            controller.setAudioOutputDevice(coreAudioUID: nil)
            if audioRoutedController === controller {
                audioRoutedController = nil
            }
        }
    }

    private func restoreAudioRouting() {
        audioRoutedController?.setAudioOutputDevice(coreAudioUID: nil)
        audioRoutedController = nil
    }

    // MARK: - Color Bars Helper

    private func emitNextColorBarsFrame() {
        guard isColorBarsActive, let converter, let selection = activeSelection else { return }
        guard let pb = converter.makeColorBarsPixelBuffer(frameIndex: colorBarsFrameIndex) else { return }
        let effectiveFPS = activeNegotiatedFrameRate ?? selection.frameRate
        let seconds = Double(colorBarsFrameIndex) / max(effectiveFPS, 1.0)
        let tc = embedSMPTETimecode
            ? CleanfeedSMPTETime.make(
                playbackSeconds: seconds,
                sourceStartTimecode: "01:00:00:00",
                sourceFrameRate: effectiveFPS,
                outputFrameRate: effectiveFPS
            )
            : nil
        sink.submitFrame(pb, smpteTime: tc, generation: activeSinkGeneration)
        colorBarsFrameIndex += 1
    }
}
