// Aagedal Media Player
// Copyright © 2026 Truls Aagedal
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Secondary macOS display discovery, hot-plug monitoring, capability evaluation,
// and deterministic resolution / refresh-rate selection for cleanfeed output.

import AppKit
import Combine
import CoreAudio
import CoreGraphics
import Foundation
import OSLog

// MARK: - User Preferences

nonisolated enum CleanfeedDisplayResolutionMode: String, CaseIterable, Sendable, Identifiable {
    case keepCurrent = "keepCurrent"
    case hd720 = "720p"
    case hd1080 = "1080p"
    case uhd2160 = "2160p"
    case matchUpTo1080 = "match1080"
    case matchUpTo2160 = "match2160"
    case matchSource = "matchSource"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .keepCurrent: "Keep Current Resolution"
        case .hd720: "720p HD (1280×720)"
        case .hd1080: "1080p HD (1920×1080)"
        case .uhd2160: "2160p UHD (3840×2160)"
        case .matchUpTo1080: "Match Source (Max 1080p)"
        case .matchUpTo2160: "Match Source (Max 2160p UHD)"
        case .matchSource: "Match Source (Display Max)"
        }
    }

    var fixedDimensions: (width: Int, height: Int)? {
        switch self {
        case .hd720: (1280, 720)
        case .hd1080: (1920, 1080)
        case .uhd2160: (3840, 2160)
        case .keepCurrent, .matchUpTo1080, .matchUpTo2160, .matchSource: nil
        }
    }

    var maxDimensions: (width: Int, height: Int)? {
        switch self {
        case .hd720: (1280, 720)
        case .hd1080, .matchUpTo1080: (1920, 1080)
        case .uhd2160, .matchUpTo2160: (3840, 2160)
        case .keepCurrent, .matchSource: nil
        }
    }
}

nonisolated enum CleanfeedDisplayFrameRateMode: String, CaseIterable, Sendable, Identifiable {
    case matchSource = "matchSource"
    case keepCurrent = "keepCurrent"
    case matchMax60 = "auto60"
    case fps23_98 = "23.98"
    case fps24 = "24"
    case fps25 = "25"
    case fps29_97 = "29.97"
    case fps30 = "30"
    case fps50 = "50"
    case fps59_94 = "59.94"
    case fps60 = "60"
    case fps120 = "120"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .matchSource: "Match Source Frame Rate"
        case .keepCurrent: "Keep Current Refresh Rate"
        case .matchMax60: "Match Source (Max 60 Hz)"
        case .fps23_98: "23.98 Hz"
        case .fps24: "24 Hz"
        case .fps25: "25 Hz"
        case .fps29_97: "29.97 Hz"
        case .fps30: "30 Hz"
        case .fps50: "50 Hz"
        case .fps59_94: "59.94 Hz"
        case .fps60: "60 Hz"
        case .fps120: "120 Hz"
        }
    }

    var fixedFrameRate: Double? {
        switch self {
        case .matchSource, .keepCurrent, .matchMax60: nil
        case .fps23_98: 24_000.0 / 1_001.0
        case .fps24: 24.0
        case .fps25: 25.0
        case .fps29_97: 30_000.0 / 1_001.0
        case .fps30: 30.0
        case .fps50: 50.0
        case .fps59_94: 60_000.0 / 1_001.0
        case .fps60: 60.0
        case .fps120: 120.0
        }
    }

    var maxFrameRate: Double? {
        switch self {
        case .matchMax60: 60.05
        default: nil
        }
    }
}

nonisolated enum CleanfeedDisplayColorMode: String, CaseIterable, Sendable, Identifiable {
    case auto = "auto"
    case sdr709 = "rec709"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: "Auto (Display Native / EDR)"
        case .sdr709: "SDR (Rec.709)"
        }
    }
}

// MARK: - Display & Mode Models

nonisolated struct SecondaryDisplayMode: Sendable, Equatable, Hashable, Identifiable {
    let ioDisplayModeID: Int32
    let pixelWidth: Int
    let pixelHeight: Int
    let pointWidth: Int
    let pointHeight: Int
    let refreshRate: Double
    let isUsableForDesktopGUI: Bool

    var id: Int32 { ioDisplayModeID }

    var isHiDPI: Bool {
        pixelWidth > pointWidth || pixelHeight > pointHeight
    }

    var hasDiscreteRefreshRate: Bool {
        refreshRate.isFinite && refreshRate > 0.5
    }

    var resolutionLabel: String {
        "\(pixelWidth)×\(pixelHeight)"
    }

    func matchesGeometryAndRate(of other: SecondaryDisplayMode) -> Bool {
        pixelWidth == other.pixelWidth
            && pixelHeight == other.pixelHeight
            && pointWidth == other.pointWidth
            && pointHeight == other.pointHeight
            && abs(refreshRate - other.refreshRate) < 0.015
    }

    static func from(_ cgMode: CGDisplayMode) -> SecondaryDisplayMode {
        SecondaryDisplayMode(
            ioDisplayModeID: cgMode.ioDisplayModeID,
            pixelWidth: cgMode.pixelWidth,
            pixelHeight: cgMode.pixelHeight,
            pointWidth: cgMode.width,
            pointHeight: cgMode.height,
            refreshRate: cgMode.refreshRate,
            isUsableForDesktopGUI: cgMode.isUsableForDesktopGUI()
        )
    }
}

nonisolated struct SecondaryDisplayDevice: Sendable, Equatable, Identifiable {
    let displayID: CGDirectDisplayID
    let uid: String
    let name: String
    let isMainDisplay: Bool
    let isBuiltIn: Bool
    let supportsEDR: Bool
    let currentMode: SecondaryDisplayMode?
    let modes: [SecondaryDisplayMode]
    let linkedCoreAudioDeviceUID: String?

    var id: String { uid }

    var hasDiscreteRefreshRates: Bool {
        modes.contains(where: \.hasDiscreteRefreshRate)
    }
}

nonisolated struct SecondaryDisplayModeSelection: Sendable, Equatable {
    let mode: SecondaryDisplayMode
    let requestedFrameRate: Double?
    let colorMode: CleanfeedDisplayColorMode
    let requiresModeSwitch: Bool

    /// Whether this selection targets the same physical display mode and color
    /// behavior as `other`, ignoring whether the mode switch has already been
    /// applied.
    func isEquivalentOutput(to other: SecondaryDisplayModeSelection) -> Bool {
        mode.ioDisplayModeID == other.mode.ioDisplayModeID
            && colorMode == other.colorMode
    }

    func summaryLabel(actualMode: SecondaryDisplayMode? = nil, supportsEDR: Bool = false) -> String {
        let effectiveMode = actualMode ?? mode
        let colorLabel: String = switch colorMode {
        case .sdr709: "Rec.709"
        case .auto: supportsEDR ? "EDR" : "Native"
        }

        if effectiveMode.hasDiscreteRefreshRate {
            let hzText = Self.formatRate(effectiveMode.refreshRate)
            var rateSegment = "\(hzText) Hz"
            if let requested = requestedFrameRate, requested.isFinite, requested > 0 {
                if let multiple = Self.cleanIntegerMultiple(actual: effectiveMode.refreshRate, source: requested) {
                    rateSegment += " (\(multiple)× \(Self.formatRate(requested)))"
                }
            }
            return "\(effectiveMode.pixelWidth)×\(effectiveMode.pixelHeight) @ \(rateSegment) • \(colorLabel)"
        }
        return "\(effectiveMode.pixelWidth)×\(effectiveMode.pixelHeight) • \(colorLabel)"
    }

    private static func cleanIntegerMultiple(actual: Double, source: Double) -> Int? {
        guard actual > source + 0.5 else { return nil }
        for k in 2...5 {
            if abs(actual - source * Double(k)) < 0.04 * Double(k) {
                return k
            }
        }
        return nil
    }

    private static func formatRate(_ rate: Double) -> String {
        if abs(rate - rate.rounded()) < 0.01 {
            return String(Int(rate.rounded()))
        }
        return String(format: "%.2f", rate)
    }
}

// MARK: - Capabilities & Mode Selection

nonisolated struct SecondaryDisplayCapabilities: Sendable, Equatable {
    let resolutionModes: [CleanfeedDisplayResolutionMode]
    let frameRateModes: [CleanfeedDisplayFrameRateMode]
    let colorModes: [CleanfeedDisplayColorMode]

    let effectiveResolutionMode: CleanfeedDisplayResolutionMode
    let effectiveFrameRateMode: CleanfeedDisplayFrameRateMode
    let effectiveColorMode: CleanfeedDisplayColorMode

    static func evaluate(
        display: SecondaryDisplayDevice?,
        preferredResolution: CleanfeedDisplayResolutionMode,
        preferredFrameRate: CleanfeedDisplayFrameRateMode,
        preferredColor: CleanfeedDisplayColorMode
    ) -> SecondaryDisplayCapabilities {
        guard let display else {
            return SecondaryDisplayCapabilities(
                resolutionModes: [.keepCurrent, .matchSource],
                frameRateModes: [.matchSource, .keepCurrent],
                colorModes: CleanfeedDisplayColorMode.allCases,
                effectiveResolutionMode: preferredResolution,
                effectiveFrameRateMode: preferredFrameRate,
                effectiveColorMode: preferredColor
            )
        }

        let allModes = display.modes.isEmpty
            ? (display.currentMode.map { [$0] } ?? [])
            : display.modes

        // 1. Supported resolutions on this display.
        let resolutionModes = availableResolutionModes(in: allModes)
        let effectiveResolution: CleanfeedDisplayResolutionMode =
            resolutionModes.contains(preferredResolution) ? preferredResolution : .keepCurrent

        // 2. Narrow candidate pool to modes reachable under effectiveResolution.
        let resPool = modesMatchingResolution(
            in: allModes,
            mode: effectiveResolution,
            currentMode: display.currentMode
        )

        // 3. Supported refresh rates within that resolution pool.
        let frameRateModes = availableFrameRateModes(in: resPool)
        let effectiveFrameRate: CleanfeedDisplayFrameRateMode
        if frameRateModes.contains(preferredFrameRate) {
            effectiveFrameRate = preferredFrameRate
        } else if frameRateModes.contains(.matchSource) {
            effectiveFrameRate = .matchSource
        } else {
            effectiveFrameRate = .keepCurrent
        }

        let colorModes = CleanfeedDisplayColorMode.allCases
        let effectiveColor = colorModes.contains(preferredColor) ? preferredColor : .auto

        return SecondaryDisplayCapabilities(
            resolutionModes: resolutionModes,
            frameRateModes: frameRateModes,
            colorModes: colorModes,
            effectiveResolutionMode: effectiveResolution,
            effectiveFrameRateMode: effectiveFrameRate,
            effectiveColorMode: effectiveColor
        )
    }

    private static func availableResolutionModes(in pool: [SecondaryDisplayMode]) -> [CleanfeedDisplayResolutionMode] {
        var modes: [CleanfeedDisplayResolutionMode] = [.keepCurrent]
        guard !pool.isEmpty else { return modes }

        let dims = Set(pool.map { "\($0.pixelWidth)x\($0.pixelHeight)" })
        let hdDims = Set(pool.filter { $0.pixelWidth <= 1920 && $0.pixelHeight <= 1080 }.map { "\($0.pixelWidth)x\($0.pixelHeight)" })
        let hasAbove1080 = pool.contains { $0.pixelWidth > 1920 || $0.pixelHeight > 1080 }
        let hasUHD = dims.contains("3840x2160")

        for fixed: CleanfeedDisplayResolutionMode in [.hd720, .hd1080, .uhd2160] {
            if let f = fixed.fixedDimensions, dims.contains("\(f.width)x\(f.height)") {
                modes.append(fixed)
            }
        }
        if !hdDims.isEmpty && (hdDims.count > 1 || hasAbove1080) {
            modes.append(.matchUpTo1080)
        }
        if hasUHD || hasAbove1080 {
            modes.append(.matchUpTo2160)
        }
        if dims.count > 1 {
            modes.append(.matchSource)
        }
        return modes
    }

    private static func modesMatchingResolution(
        in pool: [SecondaryDisplayMode],
        mode: CleanfeedDisplayResolutionMode,
        currentMode: SecondaryDisplayMode?
    ) -> [SecondaryDisplayMode] {
        if mode == .keepCurrent, let currentMode {
            let matching = pool.filter {
                $0.pixelWidth == currentMode.pixelWidth && $0.pixelHeight == currentMode.pixelHeight
            }
            if !matching.isEmpty { return matching }
        }
        if let fixed = mode.fixedDimensions {
            let exact = pool.filter { $0.pixelWidth == fixed.width && $0.pixelHeight == fixed.height }
            if !exact.isEmpty { return exact }
        }
        if let maxDims = mode.maxDimensions {
            let capped = pool.filter { $0.pixelWidth <= maxDims.width && $0.pixelHeight <= maxDims.height }
            if !capped.isEmpty { return capped }
        }
        return pool
    }

    private static func availableFrameRateModes(in pool: [SecondaryDisplayMode]) -> [CleanfeedDisplayFrameRateMode] {
        let discreteRates = pool.map(\.refreshRate).filter { $0.isFinite && $0 > 0.5 }
        guard !discreteRates.isEmpty else { return [.keepCurrent] }

        var modes: [CleanfeedDisplayFrameRateMode] = [.matchSource, .keepCurrent]
        if discreteRates.contains(where: { $0 > 60.05 }) {
            modes.append(.matchMax60)
        }

        let fixedRates: [CleanfeedDisplayFrameRateMode] = [
            .fps23_98, .fps24, .fps25, .fps29_97, .fps30, .fps50, .fps59_94, .fps60, .fps120,
        ]
        for fixed in fixedRates {
            if let target = fixed.fixedFrameRate,
               discreteRates.contains(where: { abs($0 - target) < 0.015 }) {
                modes.append(fixed)
            }
        }
        return modes
    }
}

nonisolated enum SecondaryDisplayModeSelector {
    /// Picks the best `SecondaryDisplayMode` for a secondary macOS display given
    /// source video properties and user resolution / refresh-rate preferences.
    ///
    /// Pass `baselineMode` when cleanfeed is already active on the display so
    /// `.keepCurrent` continues to reference the user's pre-cleanfeed resolution
    /// and refresh rate rather than a previously switched mode.
    static func select(
        display: SecondaryDisplayDevice,
        source: CMIOOutputSourceDescriptor?,
        resolutionMode: CleanfeedDisplayResolutionMode = .keepCurrent,
        frameRateMode: CleanfeedDisplayFrameRateMode = .matchSource,
        colorMode: CleanfeedDisplayColorMode = .auto,
        baselineMode: SecondaryDisplayMode? = nil
    ) -> SecondaryDisplayModeSelection? {
        let referenceMode = baselineMode ?? display.currentMode
        let candidates = display.modes.isEmpty
            ? (referenceMode.map { [$0] } ?? [])
            : display.modes
        guard !candidates.isEmpty else { return nil }

        // Fast path: keep both current resolution and current refresh rate.
        if resolutionMode == .keepCurrent, frameRateMode == .keepCurrent, let ref = referenceMode {
            let needsSwitch = display.currentMode.map { !$0.matchesGeometryAndRate(of: ref) } ?? false
            return SecondaryDisplayModeSelection(
                mode: ref,
                requestedFrameRate: nil,
                colorMode: colorMode,
                requiresModeSwitch: needsSwitch
            )
        }

        // If the display reports no discrete refresh rates (e.g. VRR/virtual panel)
        // and resolution is kept current, do not attempt a mode switch.
        if resolutionMode == .keepCurrent,
           !candidates.contains(where: \.hasDiscreteRefreshRate),
           let ref = referenceMode {
            return SecondaryDisplayModeSelection(
                mode: ref,
                requestedFrameRate: nil,
                colorMode: colorMode,
                requiresModeSwitch: false
            )
        }

        // 1. Resolution pool capping.
        let resolutionPool: [SecondaryDisplayMode]
        if resolutionMode == .keepCurrent, let ref = referenceMode {
            let exact = candidates.filter {
                $0.pixelWidth == ref.pixelWidth && $0.pixelHeight == ref.pixelHeight
            }
            resolutionPool = exact.isEmpty ? candidates : exact
        } else if let maxDims = resolutionMode.maxDimensions {
            let capped = candidates.filter {
                $0.pixelWidth <= maxDims.width && $0.pixelHeight <= maxDims.height
            }
            resolutionPool = capped.isEmpty ? candidates : capped
        } else {
            resolutionPool = candidates
        }

        // 2. Refresh rate pool capping (e.g. Max 60 Hz).
        let eligiblePool: [SecondaryDisplayMode]
        if let maxFPS = frameRateMode.maxFrameRate {
            let capped = resolutionPool.filter { $0.hasDiscreteRefreshRate && $0.refreshRate <= maxFPS }
            eligiblePool = capped.isEmpty ? resolutionPool : capped
        } else {
            eligiblePool = resolutionPool
        }

        // 3. Desired physical dimensions.
        let desiredWidth: Int
        let desiredHeight: Int
        let preferSamePoints: (width: Int, height: Int)?
        if resolutionMode == .keepCurrent, let ref = referenceMode {
            desiredWidth = ref.pixelWidth
            desiredHeight = ref.pixelHeight
            preferSamePoints = (ref.pointWidth, ref.pointHeight)
        } else if let fixed = resolutionMode.fixedDimensions {
            desiredWidth = fixed.width
            desiredHeight = fixed.height
            preferSamePoints = nil
        } else {
            let sw = source?.width ?? referenceMode?.pixelWidth ?? 1920
            let sh = source?.height ?? referenceMode?.pixelHeight ?? 1080
            if let maxDims = resolutionMode.maxDimensions,
               sw > maxDims.width || sh > maxDims.height {
                desiredWidth = maxDims.width
                desiredHeight = maxDims.height
            } else {
                desiredWidth = sw
                desiredHeight = sh
            }
            preferSamePoints = nil
        }

        // 4. Desired refresh rate.
        let desiredFPS: Double?
        let requestedForLabel: Double?
        switch frameRateMode {
        case .keepCurrent:
            let refRate = referenceMode?.refreshRate
            desiredFPS = refRate.flatMap { $0.isFinite && $0 > 0.5 ? $0 : nil }
            requestedForLabel = nil
        case .matchSource:
            if let sourceFPS = source?.frameRate, sourceFPS.isFinite, sourceFPS > 0.5 {
                desiredFPS = sourceFPS
                requestedForLabel = sourceFPS
            } else {
                let refRate = referenceMode?.refreshRate
                desiredFPS = refRate.flatMap { $0.isFinite && $0 > 0.5 ? $0 : nil }
                requestedForLabel = nil
            }
        case .matchMax60:
            if let sourceFPS = source?.frameRate, sourceFPS.isFinite, sourceFPS > 0.5 {
                if sourceFPS > 60.05 {
                    let halved = sourceFPS / 2.0
                    desiredFPS = halved <= 60.05 ? halved : 60.0
                } else {
                    desiredFPS = sourceFPS
                }
                requestedForLabel = desiredFPS
            } else {
                desiredFPS = 60.0
                requestedForLabel = nil
            }
        default:
            desiredFPS = frameRateMode.fixedFrameRate
            requestedForLabel = frameRateMode.fixedFrameRate
        }

        // 5. Score every candidate deterministically.
        var bestMode: SecondaryDisplayMode?
        var bestScore = Int.min

        for mode in eligiblePool {
            let resScore = resolutionScore(
                mode: mode,
                desiredWidth: desiredWidth,
                desiredHeight: desiredHeight,
                preferSamePoints: preferSamePoints,
                preferNonHiDPI: resolutionMode != .keepCurrent
            )
            let fpsScore: Int
            if let targetFPS = desiredFPS, mode.hasDiscreteRefreshRate {
                fpsScore = frameRateScore(actual: mode.refreshRate, desired: targetFPS)
            } else {
                fpsScore = 0
            }
            let guiBonus = mode.isUsableForDesktopGUI ? 400 : 0
            let stabilityBonus = (display.currentMode?.ioDisplayModeID == mode.ioDisplayModeID) ? 500 : 0

            let total = resScore + fpsScore + guiBonus + stabilityBonus
            if total > bestScore {
                bestScore = total
                bestMode = mode
            }
        }

        guard let chosen = bestMode else { return nil }
        let requiresSwitch: Bool
        if let current = display.currentMode {
            requiresSwitch = !current.matchesGeometryAndRate(of: chosen)
        } else {
            requiresSwitch = true
        }

        return SecondaryDisplayModeSelection(
            mode: chosen,
            requestedFrameRate: requestedForLabel,
            colorMode: colorMode,
            requiresModeSwitch: requiresSwitch
        )
    }

    private static func resolutionScore(
        mode: SecondaryDisplayMode,
        desiredWidth: Int,
        desiredHeight: Int,
        preferSamePoints: (width: Int, height: Int)?,
        preferNonHiDPI: Bool
    ) -> Int {
        var score: Int
        if mode.pixelWidth == desiredWidth && mode.pixelHeight == desiredHeight {
            score = 100_000
        } else {
            let standardBonus = (mode.pixelWidth == 1920 && mode.pixelHeight == 1080)
                || (mode.pixelWidth == 3840 && mode.pixelHeight == 2160) ? 4_000 : 0
            let coversTarget = mode.pixelWidth >= desiredWidth && mode.pixelHeight >= desiredHeight
            let dist = abs(mode.pixelWidth - desiredWidth) + abs(mode.pixelHeight - desiredHeight)
            if coversTarget {
                score = 70_000 + standardBonus - min(dist, 20_000)
            } else {
                score = 40_000 + standardBonus - min(dist, 30_000)
            }
        }

        if let samePoints = preferSamePoints {
            // Keeping the same logical desktop geometry avoids rearranging windows
            // when only switching refresh rate, while still letting a better
            // refresh rate win if it only exists in native 1x mode.
            if mode.pointWidth == samePoints.width && mode.pointHeight == samePoints.height {
                score += 4_000
            }
        } else if preferNonHiDPI && !mode.isHiDPI {
            // Explicit resolution changes prefer native 1:1 physical pixels.
            score += 3_000
        }

        return score
    }

    private static func frameRateScore(actual: Double, desired: Double) -> Int {
        let diff = abs(actual - desired)
        if diff < 0.015 { return 60_000 }
        if diff < 0.05 { return 58_000 - Int(diff * 10_000) }

        // Clean integer multiples (2x..5x): e.g. 24 -> 48/72/120, 25 -> 50/100,
        // 23.976 -> 47.952/119.88, 29.97 -> 59.94/119.88.
        for k in 2...5 {
            let multDiff = abs(actual - desired * Double(k))
            if multDiff < 0.04 * Double(k) {
                return 48_000 - (k - 2) * 500 - Int(multDiff * 500)
            }
        }

        // Exact 1/2 divisor (e.g. 120 fps on 60 Hz display).
        if abs(actual * 2.0 - desired) < 0.08 {
            return 36_000
        }

        // Close broadcast family (23.976 <-> 24.0, 29.97 <-> 30.0, 59.94 <-> 60.0).
        if diff < 0.12 {
            return 34_000 - Int(diff * 5_000)
        }

        if actual >= desired {
            return 20_000 - min(Int((actual - desired) * 100), 15_000)
        }
        return 10_000 - min(Int((desired - actual) * 100), 9_000)
    }
}

// MARK: - NSScreen Helpers

extension NSScreen {
    var cleanfeedDisplayID: CGDirectDisplayID? {
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        return CGDirectDisplayID(number.uint32Value)
    }
}

// MARK: - CoreGraphics Discovery & Linked Display Audio

@MainActor
enum SecondaryDisplayDiscovery {
    private static let logger = Logger(subsystem: "com.aagedal.MediaPlayer", category: "CleanfeedDisplay")

    static func discoverSecondaryDisplays() -> [SecondaryDisplayDevice] {
        let screens = NSScreen.screens
        guard screens.count > 1 else { return [] }

        let mainID = CGMainDisplayID()
        let audioDevices = discoverDisplayAudioDevices()

        var seenUIDCounts: [String: Int] = [:]
        var result: [SecondaryDisplayDevice] = []

        for screen in screens {
            guard let displayID = screen.cleanfeedDisplayID else { continue }
            // Never expose the primary menu-bar display or a mirrored display.
            if displayID == mainID { continue }
            if CGDisplayMirrorsDisplay(displayID) != kCGNullDirectDisplay { continue }

            let baseUID = stableDisplayUID(for: displayID)
            let count = (seenUIDCounts[baseUID] ?? 0) + 1
            seenUIDCounts[baseUID] = count
            let uid = count == 1 ? baseUID : "\(baseUID)#\(count)"

            let name = screen.localizedName.isEmpty ? "Display \(displayID)" : screen.localizedName
            let isBuiltIn = CGDisplayIsBuiltin(displayID) != 0
            let supportsEDR = screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1.0
            let currentMode = CGDisplayCopyDisplayMode(displayID).map(SecondaryDisplayMode.from)
            let modes = readModes(for: displayID, currentModeID: currentMode?.ioDisplayModeID)
            let linkedAudioUID = matchAudioDeviceUID(displayName: name, candidates: audioDevices)

            result.append(SecondaryDisplayDevice(
                displayID: displayID,
                uid: uid,
                name: name,
                isMainDisplay: false,
                isBuiltIn: isBuiltIn,
                supportsEDR: supportsEDR,
                currentMode: currentMode,
                modes: modes,
                linkedCoreAudioDeviceUID: linkedAudioUID
            ))
        }

        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func copyLiveDisplayMode(displayID: CGDirectDisplayID, matching mode: SecondaryDisplayMode) -> CGDisplayMode? {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let cfArray = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode] else {
            return nil
        }
        if let exactID = cfArray.first(where: { $0.ioDisplayModeID == mode.ioDisplayModeID }) {
            return exactID
        }
        return cfArray.first { candidate in
            candidate.pixelWidth == mode.pixelWidth
                && candidate.pixelHeight == mode.pixelHeight
                && candidate.width == mode.pointWidth
                && candidate.height == mode.pointHeight
                && abs(candidate.refreshRate - mode.refreshRate) < 0.015
        }
    }

    private static func stableDisplayUID(for displayID: CGDirectDisplayID) -> String {
        let vendor = CGDisplayVendorNumber(displayID)
        let model = CGDisplayModelNumber(displayID)
        let serial = CGDisplaySerialNumber(displayID)
        if serial != 0 {
            return String(format: "display:%04X-%04X-%08X", vendor, model, serial)
        }
        let unit = CGDisplayUnitNumber(displayID)
        return String(format: "display:%04X-%04X-u%u", vendor, model, unit)
    }

    private static func readModes(for displayID: CGDirectDisplayID, currentModeID: Int32?) -> [SecondaryDisplayMode] {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let rawModes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode] else {
            return []
        }

        // Deduplicate identical (pixelSize, pointSize, refreshRate) entries while
        // preserving the active mode ID and desktop-usable modes.
        struct ModeKey: Hashable {
            let pixelWidth: Int
            let pixelHeight: Int
            let pointWidth: Int
            let pointHeight: Int
            let rateMillis: Int
        }

        var bestByKey: [ModeKey: SecondaryDisplayMode] = [:]
        for cgMode in rawModes {
            let mode = SecondaryDisplayMode.from(cgMode)
            guard mode.pixelWidth > 0, mode.pixelHeight > 0 else { continue }
            let key = ModeKey(
                pixelWidth: mode.pixelWidth,
                pixelHeight: mode.pixelHeight,
                pointWidth: mode.pointWidth,
                pointHeight: mode.pointHeight,
                rateMillis: Int((mode.refreshRate * 1000.0).rounded())
            )
            if let existing = bestByKey[key] {
                if mode.ioDisplayModeID == currentModeID {
                    bestByKey[key] = mode
                } else if existing.ioDisplayModeID != currentModeID,
                          mode.isUsableForDesktopGUI && !existing.isUsableForDesktopGUI {
                    bestByKey[key] = mode
                }
            } else {
                bestByKey[key] = mode
            }
        }

        return bestByKey.values.sorted { lhs, rhs in
            if lhs.pixelWidth != rhs.pixelWidth { return lhs.pixelWidth < rhs.pixelWidth }
            if lhs.pixelHeight != rhs.pixelHeight { return lhs.pixelHeight < rhs.pixelHeight }
            if lhs.refreshRate != rhs.refreshRate { return lhs.refreshRate < rhs.refreshRate }
            return lhs.pointWidth < rhs.pointWidth
        }
    }

    // MARK: - Best-Effort HDMI / DisplayPort CoreAudio Device Matching

    private struct DisplayAudioDeviceInfo {
        let uid: String
        let name: String
    }

    private static func discoverDisplayAudioDevices() -> [DisplayAudioDeviceInfo] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
              size > 0 else { return [] }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceIDs) == noErr else {
            return []
        }

        var matches: [DisplayAudioDeviceInfo] = []
        for deviceID in deviceIDs {
            guard hasAudioOutputChannels(deviceID) else { continue }
            guard let transport = readAudioUInt32(deviceID, selector: kAudioDevicePropertyTransportType),
                  transport == kAudioDeviceTransportTypeHDMI
                    || transport == kAudioDeviceTransportTypeDisplayPort
                    || transport == kAudioDeviceTransportTypeThunderbolt else {
                continue
            }
            guard let uid = readAudioString(deviceID, selector: kAudioDevicePropertyDeviceUID),
                  let name = readAudioString(deviceID, selector: kAudioObjectPropertyName),
                  !uid.isEmpty, !name.isEmpty else {
                continue
            }
            matches.append(DisplayAudioDeviceInfo(uid: uid, name: name))
        }
        return matches
    }

    private static func matchAudioDeviceUID(displayName: String, candidates: [DisplayAudioDeviceInfo]) -> String? {
        let normalizedDisplay = displayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedDisplay.isEmpty else { return nil }
        if let exact = candidates.first(where: { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalizedDisplay }) {
            return exact.uid
        }
        if let contains = candidates.first(where: {
            let candidateName = $0.name.lowercased()
            return candidateName.contains(normalizedDisplay) || normalizedDisplay.contains(candidateName)
        }) {
            return contains.uid
        }
        return nil
    }

    private static func hasAudioOutputChannels(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr,
              size > 0 else { return false }

        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { buffer.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, buffer) == noErr else {
            return false
        }
        let audioBufferList = UnsafeMutableAudioBufferListPointer(buffer.assumingMemoryBound(to: AudioBufferList.self))
        return audioBufferList.contains { $0.mNumberChannels > 0 }
    }

    private static func readAudioUInt32(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    private static func readAudioString(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return nil }
        var unmanagedString: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &unmanagedString) { ptr in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, ptr)
        }
        guard status == noErr else { return nil }
        return unmanagedString?.takeRetainedValue() as String?
    }
}

// MARK: - Live Hot-Plug Monitor

@MainActor
final class SecondaryDisplayMonitor: ObservableObject {
    @Published private(set) var displays: [SecondaryDisplayDevice] = []

    private nonisolated(unsafe) var screenObserver: NSObjectProtocol?

    init() {
        refresh()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
    }

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
    }

    func refresh() {
        let discovered = SecondaryDisplayDiscovery.discoverSecondaryDisplays()
        if discovered != displays {
            displays = discovered
        }
    }
}
