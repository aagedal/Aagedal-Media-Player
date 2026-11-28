// Aagedal Media Player
// Copyright © 2026 Truls Aagedal
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Manages CoreGraphics display mode switching (with automatic `.forAppOnly`
// restoration) and the chrome-free fullscreen cleanfeed window on a secondary
// macOS display.

import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import OSLog
import QuartzCore

nonisolated enum SecondaryDisplayOutputError: Error, LocalizedError, Sendable {
    case displayNotConnected(String)
    case modeUnavailable(String)
    case modeSwitchFailed(String, CGError)

    var errorDescription: String? {
        switch self {
        case .displayNotConnected(let name):
            "\(name) is no longer connected."
        case .modeUnavailable(let name):
            "The selected resolution or refresh rate is no longer advertised by \(name)."
        case .modeSwitchFailed(let name, let err):
            "Could not switch display mode on \(name) (CoreGraphics error \(err.rawValue))."
        }
    }
}

// MARK: - Non-Focus-Stealing Borderless Window

private final class SecondaryCleanfeedWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Metal Surface View (Layer Assigned Before wantsLayer = true)

private final class SecondaryDisplayMPVView: NSView {
    let metalLayer = MPVMetalLayer()
    var onDrawableSizeChanged: ((CGSize) -> Void)?
    private var lastDrawableSize: CGSize = .zero

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        metalLayer.displaySyncEnabled = true
        metalLayer.backgroundColor = CGColor(gray: 0, alpha: 1)
        // Critical order required by MoltenVK / MPVMetalLayer: assign layer before wantsLayer = true.
        layer = metalLayer
        wantsLayer = true
        autoresizingMask = [.width, .height]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        updateDrawableGeometry()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableGeometry()
    }

    func updateDrawableGeometry() {
        let scale = window?.screen?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1.0
        metalLayer.contentsScale = scale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.frame = bounds
        CATransaction.commit()

        let pixelSize = CGSize(
            width: max(1, (bounds.width * scale).rounded()),
            height: max(1, (bounds.height * scale).rounded())
        )
        if pixelSize != lastDrawableSize, pixelSize.width > 1, pixelSize.height > 1 {
            lastDrawableSize = pixelSize
            metalLayer.drawableSize = pixelSize
            onDrawableSizeChanged?(pixelSize)
        }
    }
}

// MARK: - Host View (Black Backdrop + Cursor Auto-Hide + Mode Layers)

private final class SecondaryCleanfeedHostView: NSView {
    private var trackingAreaRef: NSTrackingArea?
    private nonisolated(unsafe) var isCursorHidden = false

    private(set) var mpvView: SecondaryDisplayMPVView?
    private var avPlayerLayer: AVPlayerLayer?
    private var colorBarsLayer: CALayer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = CGColor(gray: 0, alpha: 1)
        autoresizingMask = [.width, .height]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if isCursorHidden {
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    NSCursor.unhide()
                }
            } else {
                DispatchQueue.main.async {
                    NSCursor.unhide()
                }
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if !isCursorHidden {
            NSCursor.hide()
            isCursorHidden = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        unhideCursorIfNeeded()
    }

    func unhideCursorIfNeeded() {
        if isCursorHidden {
            NSCursor.unhide()
            isCursorHidden = false
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mpvView?.frame = bounds
        mpvView?.updateDrawableGeometry()
        avPlayerLayer?.frame = bounds
        colorBarsLayer?.frame = bounds
        CATransaction.commit()
    }

    func clearPresentedContent() {
        mpvView?.onDrawableSizeChanged = nil
        mpvView?.removeFromSuperview()
        mpvView = nil

        avPlayerLayer?.player = nil
        avPlayerLayer?.removeFromSuperlayer()
        avPlayerLayer = nil

        colorBarsLayer?.removeFromSuperlayer()
        colorBarsLayer = nil
    }

    func prepareMPVView(allowsEDR: Bool, onDrawableSizeChanged: ((CGSize) -> Void)?) -> MPVMetalLayer {
        if let existing = mpvView {
            existing.metalLayer.wantsExtendedDynamicRangeContent = allowsEDR
            existing.onDrawableSizeChanged = onDrawableSizeChanged
            existing.frame = bounds
            existing.updateDrawableGeometry()
            return existing.metalLayer
        }
        clearPresentedContent()
        let view = SecondaryDisplayMPVView(frame: bounds)
        view.metalLayer.wantsExtendedDynamicRangeContent = allowsEDR
        view.onDrawableSizeChanged = onDrawableSizeChanged
        addSubview(view)
        view.frame = bounds
        view.updateDrawableGeometry()
        mpvView = view
        return view.metalLayer
    }

    func showAVPlayer(_ player: AVPlayer) {
        if let existing = avPlayerLayer {
            if existing.player !== player {
                existing.player = player
            }
            existing.frame = bounds
            return
        }
        clearPresentedContent()
        let playerLayer = AVPlayerLayer(player: player)
        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = CGColor(gray: 0, alpha: 1)
        playerLayer.frame = bounds
        layer?.addSublayer(playerLayer)
        avPlayerLayer = playerLayer
    }

    func showColorBars(image: CGImage) {
        clearPresentedContent()
        let imageLayer = CALayer()
        imageLayer.contents = image
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.backgroundColor = CGColor(gray: 0, alpha: 1)
        imageLayer.frame = bounds
        layer?.addSublayer(imageLayer)
        colorBarsLayer = imageLayer
    }
}

// MARK: - Secondary Display Output Controller

@MainActor
final class SecondaryDisplayOutputController {
    private let logger = Logger(subsystem: "com.aagedal.MediaPlayer", category: "CleanfeedDisplay")

    private var activeDisplayID: CGDirectDisplayID?
    private var window: SecondaryCleanfeedWindow?
    private var hostView: SecondaryCleanfeedHostView?
    private nonisolated(unsafe) var screenObserver: NSObjectProtocol?

    // Saved original pre-cleanfeed modes per display so stopping cleanfeed (or
    // switching clips/displays) always restores the user's original mode.
    private var savedOriginalCGMode: [CGDirectDisplayID: CGDisplayMode] = [:]
    private var savedOriginalSnapshot: [CGDirectDisplayID: SecondaryDisplayMode] = [:]

    var onDrawableSizeChanged: ((CGSize) -> Void)?

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
    }

    func baselineMode(for displayID: CGDirectDisplayID) -> SecondaryDisplayMode? {
        savedOriginalSnapshot[displayID]
    }

    /// Configures the secondary display mode (when needed) and presents the
    /// chrome-free fullscreen cleanfeed window on that display.
    ///
    /// Returns the actual active `SecondaryDisplayMode` read back from
    /// CoreGraphics after applying the configuration.
    @discardableResult
    func start(
        display: SecondaryDisplayDevice,
        selection: SecondaryDisplayModeSelection
    ) throws -> SecondaryDisplayMode {
        // If switching from a different display, restore the previous display first.
        if let previousID = activeDisplayID, previousID != display.displayID {
            stop()
        }

        guard let screen = screenForDisplayID(display.displayID) else {
            throw SecondaryDisplayOutputError.displayNotConnected(display.name)
        }

        let actualMode = try applyDisplayModeIfNeeded(selection: selection, on: display)
        activeDisplayID = display.displayID

        // Re-fetch screen frame after any mode transition.
        let targetScreen = screenForDisplayID(display.displayID) ?? screen
        presentWindow(on: targetScreen)
        startObservingScreenParameters()

        logger.info(
            "Secondary display cleanfeed active on \(display.name): \(selection.summaryLabel(actualMode: actualMode, supportsEDR: display.supportsEDR))"
        )
        return actualMode
    }

    func prepareMPVLayer(allowsEDR: Bool) -> MPVMetalLayer? {
        guard let hostView else { return nil }
        return hostView.prepareMPVView(allowsEDR: allowsEDR) { [weak self] size in
            self?.onDrawableSizeChanged?(size)
        }
    }

    func clearMPVLayer() {
        hostView?.clearPresentedContent()
    }

    func showAVPlayer(_ player: AVPlayer) {
        hostView?.showAVPlayer(player)
    }

    func showBlack() {
        hostView?.clearPresentedContent()
    }

    func showColorBars(width: Int, height: Int) {
        guard let hostView,
              let image = Self.makeColorBarsImage(width: max(width, 640), height: max(height, 360)) else {
            hostView?.clearPresentedContent()
            return
        }
        hostView.showColorBars(image: image)
    }

    func stop() {
        stopObservingScreenParameters()

        hostView?.unhideCursorIfNeeded()
        hostView?.clearPresentedContent()
        window?.orderOut(nil)
        window?.close()
        window = nil
        hostView = nil

        let displayToRestore = activeDisplayID
        activeDisplayID = nil

        if let displayToRestore {
            restoreDisplayMode(for: displayToRestore)
        }
        restoreAllSavedDisplayModes()
    }

    // MARK: - CoreGraphics Mode Switching & Restoration

    private func applyDisplayModeIfNeeded(
        selection: SecondaryDisplayModeSelection,
        on display: SecondaryDisplayDevice
    ) throws -> SecondaryDisplayMode {
        let displayID = display.displayID
        let currentLiveCGMode = CGDisplayCopyDisplayMode(displayID)
        let currentLiveSnapshot = currentLiveCGMode.map(SecondaryDisplayMode.from)

        // Capture the true pre-cleanfeed mode once before any switch on this display.
        if savedOriginalCGMode[displayID] == nil, let currentLiveCGMode, let currentLiveSnapshot {
            savedOriginalCGMode[displayID] = currentLiveCGMode
            savedOriginalSnapshot[displayID] = currentLiveSnapshot
        }

        if let currentLiveSnapshot, currentLiveSnapshot.matchesGeometryAndRate(of: selection.mode) {
            return currentLiveSnapshot
        }

        guard selection.requiresModeSwitch else {
            return currentLiveSnapshot ?? selection.mode
        }

        guard let targetCGMode = SecondaryDisplayDiscovery.copyLiveDisplayMode(
            displayID: displayID,
            matching: selection.mode
        ) else {
            throw SecondaryDisplayOutputError.modeUnavailable(display.name)
        }

        var config: CGDisplayConfigRef?
        let beginErr = CGBeginDisplayConfiguration(&config)
        guard beginErr == .success, let config else {
            throw SecondaryDisplayOutputError.modeSwitchFailed(display.name, beginErr)
        }

        let setErr = CGConfigureDisplayWithDisplayMode(config, displayID, targetCGMode, nil)
        guard setErr == .success else {
            CGCancelDisplayConfiguration(config)
            throw SecondaryDisplayOutputError.modeSwitchFailed(display.name, setErr)
        }

        // `.forAppOnly` ensures macOS automatically reverts the display back to
        // its original resolution and refresh rate if the app quits or crashes.
        let completeErr = CGCompleteDisplayConfiguration(config, .forAppOnly)
        guard completeErr == .success else {
            throw SecondaryDisplayOutputError.modeSwitchFailed(display.name, completeErr)
        }

        if let verified = CGDisplayCopyDisplayMode(displayID).map(SecondaryDisplayMode.from) {
            return verified
        }
        return selection.mode
    }

    private func restoreDisplayMode(for displayID: CGDirectDisplayID) {
        guard let originalMode = savedOriginalCGMode.removeValue(forKey: displayID) else {
            savedOriginalSnapshot.removeValue(forKey: displayID)
            return
        }
        let originalSnapshot = savedOriginalSnapshot.removeValue(forKey: displayID)

        // Skip restoration if the display is already disconnected or already back at original mode.
        guard screenForDisplayID(displayID) != nil else { return }
        if let live = CGDisplayCopyDisplayMode(displayID).map(SecondaryDisplayMode.from),
           let originalSnapshot,
           live.matchesGeometryAndRate(of: originalSnapshot) {
            return
        }

        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return }
        guard CGConfigureDisplayWithDisplayMode(config, displayID, originalMode, nil) == .success else {
            CGCancelDisplayConfiguration(config)
            return
        }
        let status = CGCompleteDisplayConfiguration(config, .forAppOnly)
        if status == .success {
            logger.info("Restored original display mode on display \(displayID)")
        } else {
            logger.warning("Failed to restore display mode on display \(displayID) (error \(status.rawValue))")
        }
    }

    private func restoreAllSavedDisplayModes() {
        let remaining = Array(savedOriginalCGMode.keys)
        for displayID in remaining {
            restoreDisplayMode(for: displayID)
        }
    }

    // MARK: - Window Management

    private func presentWindow(on screen: NSScreen) {
        let targetFrame = screen.frame
        if let existingWindow = window, let existingHost = hostView {
            existingWindow.setFrame(targetFrame, display: true)
            existingHost.frame = NSRect(origin: .zero, size: targetFrame.size)
            existingHost.mpvView?.updateDrawableGeometry()
            existingWindow.orderFrontRegardless()
            return
        }

        let newWindow = SecondaryCleanfeedWindow(
            contentRect: targetFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false,
            screen: screen
        )
        newWindow.backgroundColor = .black
        newWindow.isOpaque = true
        newWindow.hasShadow = false
        newWindow.isReleasedWhenClosed = false
        // Cover the secondary display's menu bar and Dock without triggering
        // macOS's Space-switching native fullscreen animation.
        newWindow.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 1)
        newWindow.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        newWindow.setFrame(targetFrame, display: false)

        let host = SecondaryCleanfeedHostView(frame: NSRect(origin: .zero, size: targetFrame.size))
        newWindow.contentView = host
        newWindow.orderFrontRegardless()

        window = newWindow
        hostView = host
    }

    private func startObservingScreenParameters() {
        guard screenObserver == nil else { return }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refitWindowToActiveDisplay()
            }
        }
    }

    private func stopObservingScreenParameters() {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
    }

    private func refitWindowToActiveDisplay() {
        guard let displayID = activeDisplayID,
              let screen = screenForDisplayID(displayID),
              let window,
              let hostView else { return }
        window.setFrame(screen.frame, display: true)
        hostView.frame = NSRect(origin: .zero, size: screen.frame.size)
        hostView.needsLayout = true
        hostView.layoutSubtreeIfNeeded()
        hostView.mpvView?.updateDrawableGeometry()
    }

    private func screenForDisplayID(_ displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { $0.cleanfeedDisplayID == displayID }
    }

    // MARK: - SMPTE Color Bars Generator

    private static func makeColorBarsImage(width: Int, height: Int) -> CGImage? {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.itur_709),
              let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }

        let w = CGFloat(width)
        let h = CGFloat(height)
        // Note: CoreGraphics origin is bottom-left.
        let topBarHeight = h * 0.67
        let midBarHeight = h * 0.08
        let bottomHeight = h - topBarHeight - midBarHeight

        let topColors: [(CGFloat, CGFloat, CGFloat)] = [
            (0.75, 0.75, 0.75), // 75% Gray
            (0.75, 0.75, 0.00), // Yellow
            (0.00, 0.75, 0.75), // Cyan
            (0.00, 0.75, 0.00), // Green
            (0.75, 0.00, 0.75), // Magenta
            (0.75, 0.00, 0.00), // Red
            (0.00, 0.00, 0.75), // Blue
        ]
        let midColors: [(CGFloat, CGFloat, CGFloat)] = [
            (0.00, 0.00, 0.75),
            (0.07, 0.07, 0.07),
            (0.75, 0.00, 0.75),
            (0.07, 0.07, 0.07),
            (0.00, 0.75, 0.75),
            (0.07, 0.07, 0.07),
            (0.75, 0.75, 0.75),
        ]

        let barWidth = w / 7.0
        for i in 0..<7 {
            let x = CGFloat(i) * barWidth
            let cTop = topColors[i]
            ctx.setFillColor(red: cTop.0, green: cTop.1, blue: cTop.2, alpha: 1.0)
            ctx.fill(CGRect(x: x, y: bottomHeight + midBarHeight, width: ceil(barWidth), height: topBarHeight))

            let cMid = midColors[i]
            ctx.setFillColor(red: cMid.0, green: cMid.1, blue: cMid.2, alpha: 1.0)
            ctx.fill(CGRect(x: x, y: bottomHeight, width: ceil(barWidth), height: midBarHeight))
        }

        // Bottom PLUGE / reference strip
        let bottomRegions: [(CGFloat, CGFloat, (CGFloat, CGFloat, CGFloat))] = [
            (0.0, 5.0 / 28.0, (0.00, 0.13, 0.30)),    // -I
            (5.0 / 28.0, 5.0 / 28.0, (1.0, 1.0, 1.0)), // 100% White
            (10.0 / 28.0, 5.0 / 28.0, (0.20, 0.00, 0.42)), // +Q
            (15.0 / 28.0, 5.0 / 28.0, (0.07, 0.07, 0.07)), // Black
            (20.0 / 28.0, 4.0 / 84.0, (0.03, 0.03, 0.03)), // Superblack
            (20.0 / 28.0 + 4.0 / 84.0, 4.0 / 84.0, (0.07, 0.07, 0.07)), // Black
            (20.0 / 28.0 + 8.0 / 84.0, 4.0 / 84.0, (0.11, 0.11, 0.11)), // +4% gray
            (24.0 / 28.0, 4.0 / 28.0, (0.07, 0.07, 0.07)), // Black
        ]
        for (startFrac, widthFrac, color) in bottomRegions {
            ctx.setFillColor(red: color.0, green: color.1, blue: color.2, alpha: 1.0)
            ctx.fill(CGRect(x: startFrac * w, y: 0, width: ceil(widthFrac * w), height: bottomHeight))
        }

        return ctx.makeImage()
    }
}
