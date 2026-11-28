// Aagedal Media Player
// Copyright © 2026 Truls Aagedal
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Combine
import AppKit
import Libmpv
import OSLog

/// Free function used as the mpv wakeup callback.  Defined at file scope
/// so it is `nonisolated` and does NOT inherit `@MainActor` isolation from
/// `MPVPlayer` (which is implicitly `@MainActor` under Swift 6's default
/// actor isolation).  This prevents a runtime `dispatch_assert_queue` crash
/// when mpv invokes the callback from its own background thread.
private nonisolated func mpvWakeupCallback(_ ctx: UnsafeMutableRawPointer?) {
    guard let ctx else { return }
    let player = Unmanaged<MPVPlayer>.fromOpaque(ctx).takeUnretainedValue()
    player.readEvents()
}

/// MPV Player - NOT an actor to allow background thread access for event handling
/// All @Published property updates are dispatched to main thread
/// Marked @unchecked Sendable because we handle thread safety manually with DispatchQueue
final class MPVPlayer: NSObject, ObservableObject, MPVNativeAudioProbeClient, @unchecked Sendable {
    private let logger = Logger(subsystem: "com.aagedal.MediaPlayer", category: "MPVPlayer")

    // MPV context
    private nonisolated(unsafe) var mpv: OpaquePointer?
    private var metalLayer: MPVMetalLayer?
    private let queue = DispatchQueue(label: "com.aagedal.mpv", qos: .userInitiated)
    private nonisolated(unsafe) var seekScheduler = MPVSeekScheduler()
    private nonisolated(unsafe) var commandQueue = MPVCommandQueue()
    private var requestedRate: Float = 1
    private(set) var requestedAudioSyncOffsetSeconds: Double = 0

    func setAudioSyncOffset(milliseconds: Double) {
        guard let value = AudioSyncOffset.validatedMilliseconds(milliseconds) else { return }
        requestedAudioSyncOffsetSeconds = value / 1000
        setDoubleAsync(MPVProperty.audioDelay, requestedAudioSyncOffsetSeconds)
    }

    // MARK: - Presentation settings

    private(set) var requestedDeinterlace = DeinterlaceMode.auto
    private(set) var requestedPictureAdjustments = VideoPictureAdjustments()
    private(set) var requestedSubtitlePresentation = SubtitlePresentation()
    private(set) var externalSubtitlePaths: [String] = []
    /// The decoder-raster candidate must present undeinterlaced frames.
    private var locksDeinterlace = false

    func setDeinterlace(_ mode: DeinterlaceMode) {
        requestedDeinterlace = mode
        guard !locksDeinterlace else { return }
        commandAsync("set", args: [MPVProperty.deinterlace, mode.mpvValue])
    }

    func setPictureAdjustments(_ adjustments: VideoPictureAdjustments) {
        let previous = requestedPictureAdjustments
        requestedPictureAdjustments = adjustments
        for kind in VideoPictureAdjustments.Kind.allCases where previous[kind] != adjustments[kind] {
            commandAsync("set", args: [kind.mpvProperty, String(Int(adjustments[kind]))])
        }
    }

    func setSubtitlePresentation(_ presentation: SubtitlePresentation) {
        let previous = requestedSubtitlePresentation
        requestedSubtitlePresentation = presentation
        if previous.delayMilliseconds != presentation.delayMilliseconds {
            commandAsync("set", args: [MPVProperty.subDelay, String(presentation.delayMilliseconds / 1000)])
        }
        if previous.scale != presentation.scale {
            commandAsync("set", args: [MPVProperty.subScale, String(presentation.scale)])
        }
        if previous.position != presentation.position {
            commandAsync("set", args: [MPVProperty.subPos, String(presentation.position)])
        }
    }

    /// Paths are re-added after every file load so a rebuilt backend keeps them.
    func setExternalSubtitles(_ urls: [URL]) {
        externalSubtitlePaths = urls.map(\.path)
    }

    /// Adds and selects a subtitle file for the loaded media. Returns its mpv track ID.
    /// mpv reads and parses the file inside `sub-add`, so the command waits on
    /// `queue` rather than on the main actor for a large or network file.
    func addExternalSubtitle(_ url: URL) async -> Int32? {
        guard isFileLoaded else { return nil }
        let path = url.path
        let generation = mediaLoadGeneration
        let trackID: Int64? = await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self, let context = self.mpv,
                      MPVNativeAudioMeter.command(context, ["sub-add", path, "select"]) else {
                    continuation.resume(returning: nil)
                    return
                }
                var sid = Int64()
                let status = mpv_get_property(context, MPVProperty.sid, MPV_FORMAT_INT64, &sid)
                continuation.resume(returning: status >= 0 && sid > 0 ? sid : nil)
            }
        }
        // A file loaded meanwhile replaced the track list; its own re-add
        // would otherwise pick up a subtitle meant for the previous file.
        guard let trackID, mediaLoadGeneration == generation, isFileLoaded else { return nil }
        if !externalSubtitlePaths.contains(path) { externalSubtitlePaths.append(path) }
        return Int32(trackID)
    }

    /// Uses mpv's string parser so integer and float properties need no format matching.
    private func applyPresentationSettings() {
        var values = [
            (MPVProperty.subDelay, String(requestedSubtitlePresentation.delayMilliseconds / 1000)),
            (MPVProperty.subScale, String(requestedSubtitlePresentation.scale)),
            (MPVProperty.subPos, String(requestedSubtitlePresentation.position)),
        ]
        if !locksDeinterlace { values.append((MPVProperty.deinterlace, requestedDeinterlace.mpvValue)) }
        for kind in VideoPictureAdjustments.Kind.allCases where requestedPictureAdjustments[kind] != 0 {
            values.append((kind.mpvProperty, String(Int(requestedPictureAdjustments[kind]))))
        }
        for (name, value) in values {
            checkError(mpv_set_property_string(mpv, name, value), context: name)
        }
    }

    /// Reads a property's current libmpv string form after queued writes.
    nonisolated func propertyStringSnapshot(_ name: String) -> String? {
        queue.sync {
            guard let context = mpv else { return nil }
            return stringPropertyLocked(name, context: context)
        }
    }

    /// Read the actual libmpv value, including after asynchronous slider writes.
    nonisolated func audioSyncOffsetSnapshot() -> Double? {
        queue.sync {
            guard let context = mpv else { return nil }
            var value: Double = 0
            return mpv_get_property(context, MPVProperty.audioDelay, MPV_FORMAT_DOUBLE, &value) >= 0 ? value : nil
        }
    }

    // Published properties for playback state
    @Published var isPlaying = false
    @Published var duration: Double = 0
    @Published var timePos: Double = 0
    @Published var volume: Double = 100 {
        didSet {
            // Slider tracking can produce dozens of updates per second. A
            // synchronous libmpv property write here blocks AppKit's nested
            // tracking loop until mpv applies every intermediate value, which
            // makes the thumb and audible gain trail the pointer.
            setDoubleAsync(MPVProperty.volume, PlaybackVolume.mpvValue(for: volume))
        }
    }
    @Published var isMuted: Bool = false {
        didSet {
            setFlagAsync(MPVProperty.mute, isMuted)
        }
    }
    @Published var isSeekable = false
    @Published var isBusy = false
    @Published var isFileLoaded = false
    @Published private(set) var hasReachedEOF = false
    @Published var videoAspectRatio: CGFloat?
    @Published var videoSourceSize: NSSize?
    @Published var error: String?
    @Published private(set) var errorStage: PlaybackFailureStage = .loading
    @Published var videoGamma: String?
    @Published var videoSigPeak: Double = 1.0
    /// Nil when the file has at most one edition (mpv reports the property
    /// as unavailable).
    @Published private(set) var currentEditionID: Int?

    /// Fires when mpv itself gives up on backward playback (it emits
    /// "Backward playback is likely stuck/broken now." when its experimental
    /// algorithm can't keep up with the file — typically high-bitrate HEVC
    /// content with mid-stream parameter-set changes). Subscribers should
    /// fall back to a different reverse-playback strategy.
    let backwardPlaybackFailed = PassthroughSubject<Void, Never>()

    private var correctsReflection = false
    private var isLiveLoupePlayer = false
    private var isCleanfeedPlayer = false
    private var cleanfeedColorSpace: CleanfeedColorSpace?
    private var requestedAudioDevice: String?
    private var liveLoupeViewport: LoupeVideoViewport?
    private var liveLoupeNearest = true

    /// An independent, silent decoder. It does not retain the experimental
    /// native-raster cache; paused inspection belongs to the primary player.
    func makeLiveLoupePlayer() -> MPVPlayer {
        let player = MPVPlayer(correctsReflection: correctsReflection)
        player.isLiveLoupePlayer = true
        player.disableAudioTrack()
        player.isMuted = true
        player.volume = 0
        return player
    }

    /// An independent, silent decoder targeting a cleanfeed raster and optional
    /// explicit broadcast color space (CoreMediaIO or secondary display output).
    /// Pass `nil` for `colorSpace` to let macOS WindowServer / EDR manage color
    /// natively on a secondary display.
    func makeCleanfeedPlayer(colorSpace: CleanfeedColorSpace?) -> MPVPlayer {
        let player = MPVPlayer(correctsReflection: correctsReflection)
        player.isCleanfeedPlayer = true
        player.cleanfeedColorSpace = colorSpace
        player.disableAudioTrack()
        player.isMuted = true
        player.volume = 0
        return player
    }

    /// Routes CoreAudio output to a specific device UID (e.g. a linked
    /// Blackmagic UltraStudio CoreAudio device), or `"auto"` when `nil`.
    func setAudioOutputDevice(coreAudioUID: String?) {
        let target = coreAudioUID.flatMap { $0.isEmpty ? nil : "coreaudio/\($0)" }
        guard target != requestedAudioDevice else { return }
        requestedAudioDevice = target
        guard mpv != nil, !isAudioTrackDisabled else { return }
        commandAsync("set", args: ["audio-device", target ?? "auto"])
    }

    func configureLiveLoupe(viewport: LoupeVideoViewport, nearest: Bool, force: Bool = false) {
        guard force || viewport != liveLoupeViewport || nearest != liveLoupeNearest else { return }
        liveLoupeViewport = viewport
        liveLoupeNearest = nearest
        applyLiveLoupeViewport()
    }

    private func applyLiveLoupeViewport() {
        guard isLiveLoupePlayer, mpv != nil, let viewport = liveLoupeViewport else { return }
        setDoubleAsync("video-zoom", viewport.zoom)
        setDoubleAsync("video-pan-x", viewport.panX)
        setDoubleAsync("video-pan-y", viewport.panY)
        commandAsync("set", args: ["scale", liveLoupeNearest ? "nearest" : "bilinear"])
        commandAsync("set", args: ["dscale", liveLoupeNearest ? "nearest" : "bilinear"])
    }

    private var supportsDecoderRasterCapture = false
    private var supportsDecoderRasterTransforms = false
    // Candidate validation only. Shipping packages have no private provider;
    // opt-in keeps the bounded raster cache off by default.
    private nonisolated let enablesDecoderRasterCandidate =
        ProcessInfo.processInfo.environment["AAGEDAL_MPV_DECODER_RASTER_CANDIDATE"] == "1"
    var canInspectDecoderRaster: Bool {
        supportsDecoderRasterCapture && (!correctsReflection || supportsDecoderRasterTransforms)
    }
    private nonisolated var candidateHardwareDecoder: String {
        let value = ProcessInfo.processInfo.environment["AAGEDAL_MPV_DECODER_RASTER_HWDEC"] ?? "videotoolbox"
        return ["no", "videotoolbox", "videotoolbox-copy"].contains(value) ? value : "videotoolbox"
    }
    private var isInitialized = false
    private var startPaused = false
    private nonisolated(unsafe) var wakeupContext: UnsafeMutableRawPointer?

    // Pending load - stored when load() is called before MPV is initialized
    private var pendingURL: URL?
    private var pendingStartTime: Double = 0
    private var pendingAutostart: Bool = false
    private var pendingEdition: Int?
    private var mediaLoadTask: Task<Void, Never>?
    private var mediaLoadGeneration: UInt64 = 0
    private var rifxDetector: @Sendable (URL) -> Bool = {
        (try? RIFXAudioDecoding.isRIFX($0)) == true
    }
    private nonisolated static let loadCommandMask: UInt64 = 1 << 63
    private var shouldLoop = false
    private var isAudioTrackDisabled = false
    private var audioChannelRouting = AudioChannelRouting()
    private(set) var isAudioChannelFilterActive = false
    var isAudioTrackSelectionDisabled: Bool { isAudioTrackDisabled }

    // Start time to seek to after file loads
    private var pendingSeekAfterLoad: Double = 0

    override init() {
        super.init()
    }

    convenience init(rifxDetector: @escaping @Sendable (URL) -> Bool) {
        self.init()
        self.rifxDetector = rifxDetector
    }

    convenience init(correctsReflection: Bool) {
        self.init()
        self.correctsReflection = correctsReflection
    }

    deinit {
        // Safety net — destroy() should have been called already.
        if mpv != nil {
            mpv_set_wakeup_callback(mpv, nil, nil)
            mpv_terminate_destroy(mpv)
            mpv = nil
        }

        if let ctx = wakeupContext {
            Unmanaged<MPVPlayer>.fromOpaque(ctx).release()
            wakeupContext = nil
        }
    }

    /// Tear down the mpv context and break the Unmanaged retain cycle so
    /// this object can be deallocated.  Must be called before dropping the
    /// last external strong reference.
    func destroy() {
        cancelPendingMediaLoad()
        guard mpv != nil else { return }

        // Disable the wakeup callback first so no new readEvents() calls
        // are dispatched while we tear down.
        mpv_set_wakeup_callback(mpv, nil, nil)

        queue.sync {
            guard self.mpv != nil else { return }
            self.seekScheduler.reset()
            self.commandQueue.reset()
            mpv_terminate_destroy(self.mpv)
            self.mpv = nil
            self.nativeAudioProbeOwner = nil
            self.nativeAudioProbeHistory = nil
        }

        isInitialized = false
        monoProgrammeGraph = ""
        metalLayer = nil

        // Release the Unmanaged self-retain so deinit can run.
        if let ctx = wakeupContext {
            Unmanaged<MPVPlayer>.fromOpaque(ctx).release()
            wakeupContext = nil
        }
    }

    // MARK: - Metal Layer Binding

    /// Returns true when an existing context still owns a different layer.
    /// `wid` is fixed during setup; assigning a replacement here cannot rebind
    /// an initialized VO. Keep its old layer alive until the owner reloads.
    @discardableResult
    func attachDrawable(_ layer: MPVMetalLayer) -> Bool {
        if mpv != nil, metalLayer !== layer { return true }
        metalLayer = layer
        setupMPV()

        loadValidatedPendingMedia()
        return false
    }

    /// Last drawable size sent to MoltenVK, in pixels. Lets tests confirm that a
    /// resize reached mpv without reloading playback.
    private(set) var lastSurfaceSize: CGSize?

    /// Tells the MoltenVK context that the layer's drawableSize changed. mpv
    /// resizes its swapchain and redraws immediately, including while paused,
    /// so the picture follows the view without recreating playback. Call it
    /// after updating the layer's drawableSize.
    func updateSurfaceSize(_ size: CGSize) {
        guard let mpvCtx = mpv, size.width > 1, size.height > 1 else { return }
        let width = Int(size.width.rounded())
        let height = Int(size.height.rounded())
        lastSurfaceSize = CGSize(width: width, height: height)
        let value = "\(width)x\(height)"
        value.withCString { cString in
            var pointer = cString
            let result = mpv_set_property_async(mpvCtx, 0, "moltenvk-surface-size", MPV_FORMAT_STRING, &pointer)
            if result < 0 {
                logger.warning("Could not enqueue MPV surface size: \(String(cString: mpv_error_string(result)))")
            }
        }
    }

    private func setupMPV() {
        guard mpv == nil else {
            logger.info("MPV already initialized, skipping setup")
            return
        }

        guard let metalLayer = metalLayer else {
            logger.error("Cannot setup MPV: no Metal layer attached")
            return
        }

        decoderRasterCapability = nil
        nativeScopesCapability = nil
        nativeScopesCapabilityFailure = nil
        supportsDecoderRasterCapture = false
        supportsDecoderRasterTransforms = false
        mpv = mpv_create()
        guard mpv != nil else {
            logger.error("Failed to create MPV context")
            errorStage = .initialization
            error = "Failed to create MPV context"
            return
        }

        let profilesNativeAudio = ProcessInfo.processInfo.environment["LIVE_AUDIO_METER_PROFILE_INPUTS"] != nil
        let usesDecoderRasterCandidate = !isLiveLoupePlayer && !isCleanfeedPlayer && enablesDecoderRasterCandidate &&
            mpv_set_option_string(mpv, "aagedal-decoder-raster", "yes") >= 0
        // Warning events are also control signals: disabling them in Release
        // prevents the native reverse-playback fallback from ever firing.
        let logRequestStatus = mpv_request_log_messages(mpv, "warn")
        checkError(logRequestStatus)
        if profilesNativeAudio, logRequestStatus >= 0 {
            print("LIVE_AUDIO_METER_NATIVE_OUTPUT_LOGGING enabled")
        }

        var wid = unsafeBitCast(metalLayer, to: Int64.self)
        checkError(mpv_set_option(mpv, "wid", MPV_FORMAT_INT64, &wid), context: "wid")
        checkError(mpv_set_option_string(mpv, "vo", "gpu-next"), context: "vo")
        checkError(mpv_set_option_string(mpv, "gpu-api", "vulkan"), context: "gpu-api")
        checkError(mpv_set_option_string(mpv, "gpu-context", "moltenvk"), context: "gpu-context")
        checkError(mpv_set_option_string(mpv, "hwdec", usesDecoderRasterCandidate ? candidateHardwareDecoder :
            (correctsReflection ? "videotoolbox-copy" : "videotoolbox")), context: "hwdec")
        if correctsReflection {
            // A reflected matrix decomposes into the rotation MPV already
            // applies and a vertical flip in coded-raster coordinates. A video
            // filter fixes the surface, scopes, and screenshots together.
            checkError(mpv_set_option_string(mpv, "vf", "lavfi=[vflip]"), context: "display reflection")
        }

        checkError(mpv_set_option_string(mpv, "framedrop", "decoder+vo"), context: "framedrop")

        // Buffers required for --play-direction=backward (used for reverse
        // playback on the MPV backend). These are caps, not pre-allocations —
        // mpv only uses what it needs to hold one GOP of decoded frames.
        //
        // Large GOPs may exceed a smaller machine's budget. Keep the native
        // failure warning enabled so transport can switch to seek simulation.
        let reversalBytes = MPVPlaybackPolicy.reversalBufferBytes(
            physicalMemory: ProcessInfo.processInfo.physicalMemory
        )
        checkError(mpv_set_option_string(mpv, "video-reversal-buffer", String(reversalBytes)), context: "video-reversal-buffer")
        checkError(mpv_set_option_string(mpv, "audio-reversal-buffer", "128MiB"), context: "audio-reversal-buffer")

        if isCleanfeedPlayer {
            if let colorSpace = cleanfeedColorSpace {
                checkError(mpv_set_option_string(mpv, "target-prim", colorSpace.mpvTargetPrimaries), context: "target-prim")
                checkError(mpv_set_option_string(mpv, "target-trc", colorSpace.mpvTargetTransfer), context: "target-trc")
                checkError(
                    mpv_set_option_string(mpv, "target-colorspace-hint", colorSpace.isHDR ? "yes" : "no"),
                    context: "target-colorspace-hint"
                )
            } else {
                checkError(mpv_set_option_string(mpv, "target-colorspace-hint", "yes"), context: "target-colorspace-hint")
            }
            checkError(mpv_set_option_string(mpv, "keepaspect", "yes"), context: "keepaspect")
            checkError(mpv_set_option_string(mpv, "osd-level", "0"), context: "osd-level")
        } else {
            checkError(mpv_set_option_string(mpv, "target-colorspace-hint", "yes"), context: "target-colorspace-hint")
        }
        if !isAudioTrackDisabled, let audioDevice = requestedAudioDevice {
            checkError(mpv_set_option_string(mpv, "audio-device", audioDevice), context: "audio-device")
        }
        checkError(mpv_set_option_string(mpv, "keep-open", "yes"), context: "keep-open")
        locksDeinterlace = usesDecoderRasterCandidate
        checkError(mpv_set_option_string(mpv, "deinterlace", usesDecoderRasterCandidate ? "no" : "auto"), context: "deinterlace")
        checkError(mpv_set_option_string(mpv, "screenshot-high-bit-depth", "yes"), context: "screenshot-high-bit-depth")
        // Raw scopes use sRGB; the loupe temporarily opts into the PNG target's
        // native color space for HDR. Neither path invokes an image encoder.
        checkError(mpv_set_option_string(mpv, "screenshot-format", "png"), context: "screenshot-format")
        checkError(mpv_set_option_string(mpv, "screenshot-tag-colorspace", "no"), context: "screenshot-tag-colorspace")
        checkError(mpv_set_option_string(mpv, "screenshot-sw", "no"), context: "screenshot-sw")

        checkError(mpv_set_option_string(mpv, "input-default-bindings", "no"), context: "input-default-bindings")
        checkError(mpv_set_option_string(mpv, "input-vo-keyboard", "no"), context: "input-vo-keyboard")
        checkError(mpv_set_option_string(mpv, "load-scripts", "no"), context: "load-scripts")
        checkError(mpv_set_option_string(mpv, "sid", "no"), context: "sid")
        if isAudioTrackDisabled {
            checkError(mpv_set_option_string(mpv, "aid", "no"), context: "aid")
        }

        #if os(macOS)
        checkError(mpv_set_option_string(mpv, "input-media-keys", "no"), context: "input-media-keys")
        checkError(mpv_set_option_string(mpv, "stop-screensaver", "no"), context: "stop-screensaver")
        #endif

        let initializationStatus = mpv_initialize(mpv)
        guard initializationStatus >= 0 else {
            let message = String(cString: mpv_error_string(initializationStatus))
            logger.error("MPV initialization failed: \(message)")
            mpv_terminate_destroy(mpv)
            mpv = nil
            errorStage = .initialization
            error = "MPV initialization failed: \(message)"
            return
        }

        var availableCommands = mpv_node()
        let commandStatus = mpv_get_property(mpv, "command-list", MPV_FORMAT_NODE, &availableCommands)
        supportsDecoderRasterCapture = usesDecoderRasterCandidate && commandStatus >= 0 && Self.hasDecoderRasterCommand(availableCommands)
        var rasterVersion: Int64 = 0
        supportsDecoderRasterTransforms = supportsDecoderRasterCapture &&
            mpv_get_property(mpv, "aagedal-decoder-raster-version", MPV_FORMAT_INT64, &rasterVersion) >= 0 && rasterVersion == 2
        if correctsReflection && supportsDecoderRasterTransforms {
            // Protocol 2 resolves container/frame reflection inside the decoder.
            // The old shipping correction would flip that image a second time.
            checkError(mpv_set_property_string(mpv, "vf", ""), context: "native display reflection")
        }
        decoderRasterCapability = supportsDecoderRasterCapture
        mpv_free_node_contents(&availableCommands)

        // These values may have been assigned while load() was still pending,
        // before the drawable existed and mpv had an initialized context.
        setDouble(MPVProperty.volume, PlaybackVolume.mpvValue(for: volume))
        setDouble(MPVProperty.speed, Double(requestedRate))
        setDouble(MPVProperty.audioDelay, requestedAudioSyncOffsetSeconds)
        applyPresentationSettings()
        setFlag(MPVProperty.mute, isMuted)
        applyAudioChannelRouting()
        setLooping(shouldLoop)

        mpv_observe_property(mpv, 0, MPVProperty.timePos, MPV_FORMAT_DOUBLE)
        mpv_observe_property(mpv, 0, MPVProperty.duration, MPV_FORMAT_DOUBLE)
        mpv_observe_property(mpv, 0, MPVProperty.pause, MPV_FORMAT_FLAG)
        mpv_observe_property(mpv, 0, MPVProperty.pausedForCache, MPV_FORMAT_FLAG)
        mpv_observe_property(mpv, 0, MPVProperty.seekable, MPV_FORMAT_FLAG)
        mpv_observe_property(mpv, 0, MPVProperty.eofReached, MPV_FORMAT_FLAG)
        mpv_observe_property(mpv, 0, MPVProperty.speed, MPV_FORMAT_DOUBLE)
        mpv_observe_property(mpv, 0, MPVProperty.videoParamsDw, MPV_FORMAT_INT64)
        mpv_observe_property(mpv, 0, MPVProperty.videoParamsDh, MPV_FORMAT_INT64)
        mpv_observe_property(mpv, 0, MPVProperty.videoParamsRotate, MPV_FORMAT_INT64)
        mpv_observe_property(mpv, 0, MPVProperty.videoParamsGamma, MPV_FORMAT_STRING)
        mpv_observe_property(mpv, 0, MPVProperty.videoParamsSigPeak, MPV_FORMAT_DOUBLE)
        mpv_observe_property(mpv, 0, MPVProperty.currentEdition, MPV_FORMAT_INT64)

        wakeupContext = Unmanaged.passRetained(self).toOpaque()
        mpv_set_wakeup_callback(mpv, mpvWakeupCallback, wakeupContext)

        isInitialized = true
        applyLiveLoupeViewport()
        logger.info("MPV initialized successfully")
    }

    // MARK: - Playback Control

    /// Keep recovery independent of whether diagnostic console output is enabled.
    nonisolated func handleLogMessage(prefix: String, level: String, text: String) {
        #if DEBUG
        print("[\(prefix)] \(level): \(text)", terminator: "")
        #else
        if ProcessInfo.processInfo.environment["LIVE_AUDIO_METER_PROFILE_INPUTS"] != nil {
            print("[\(prefix)] \(level): \(text)", terminator: "")
        }
        #endif
        logger.warning("MPV [\(prefix)] \(level): \(text)")
        if text.contains("Backward playback is likely stuck") {
            DispatchQueue.main.async { [weak self] in
                self?.backwardPlaybackFailed.send()
            }
        }
    }

    /// `edition` nil lets mpv choose the file's default program, variant or edition.
    func load(url: URL, startTime: Double = 0, autostart: Bool = false, edition: Int? = nil) {
        cancelPendingMediaLoad()
        queue.sync {
            seekScheduler.reset()
            commandQueue.discardPending()
        }
        let generation = mediaLoadGeneration
        pendingURL = url
        pendingStartTime = startTime
        pendingAutostart = autostart
        pendingEdition = edition
        isFileLoaded = false
        error = nil
        errorStage = .loading

        // Even a 12-byte signature read can take seconds on sleeping/network
        // disks. Keep it off the main actor, including before a drawable exists.
        let detector = rifxDetector
        mediaLoadTask = Task { @MainActor [weak self] in
            let isRIFX = await Task.detached(priority: .userInitiated) {
                detector(url)
            }.value
            guard let self, !Task.isCancelled,
                  self.mediaLoadGeneration == generation else { return }
            self.mediaLoadTask = nil
            if isRIFX {
                if self.mpv != nil { self.commandAsync("stop") }
                self.pendingURL = nil
                self.isPlaying = false
                self.isBusy = false
                self.error = RIFXAudioDecoding.playbackUnavailable
                return
            }
            self.loadValidatedPendingMedia()
        }
    }

    private func cancelPendingMediaLoad() {
        mediaLoadGeneration &+= 1
        mediaLoadTask?.cancel()
        mediaLoadTask = nil
        pendingURL = nil
    }

    /// Called after both the signature check and drawable setup have finished,
    /// in either order. Attaching the drawable never repeats the disk read.
    private func loadValidatedPendingMedia() {
        guard mediaLoadTask == nil, mpv != nil, let url = pendingURL else { return }
        let startTime = pendingStartTime
        let autostart = pendingAutostart
        let edition = pendingEdition
        pendingURL = nil
        pendingStartTime = 0
        pendingAutostart = false
        pendingEdition = nil
        startPaused = !autostart
        pendingSeekAfterLoad = startTime
        logger.info("Loading file: \(url.lastPathComponent), startTime: \(startTime), autostart: \(autostart)")

        // Do not synchronously wait on the playback core while it opens a
        // network file. The argv form preserves paths containing whitespace.
        setFlagAsync(MPVProperty.pause, !autostart)
        // `edition` is an option, so a previous file's choice would carry over.
        commandAsync("set", args: [MPVProperty.edition, edition.map(String.init) ?? "auto"])
        let path = url.isFileURL ? url.path : url.absoluteString
        let requestID = Self.loadCommandMask | mediaLoadGeneration
        if !commandAsync("loadfile", args: [path, "replace"], requestID: requestID) {
            error = "mpv rejected the request to load this file."
        }
    }

    func play() {
        setFlagAsync(MPVProperty.pause, false)
    }

    func pause() {
        startPaused = false
        setFlagAsync(MPVProperty.pause, true)
    }

    func togglePause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func setLooping(_ enabled: Bool) {
        shouldLoop = enabled
        guard mpv != nil else { return }
        commandAsync("set", args: ["loop-file", enabled ? "inf" : "no"])
    }

    func stop() {
        cancelPendingMediaLoad()
        queue.sync { seekScheduler.reset() }
        commandAsync("stop")
        isPlaying = false
        timePos = 0
        videoAspectRatio = nil
        videoSourceSize = nil
    }

    func seek(to time: TimeInterval) {
        guard time.isFinite else { return }
        var seekTime = time
        if duration > 0 {
            let maxSeekTime = max(0, duration - 0.05)
            seekTime = min(seekTime, maxSeekTime)
        }
        seekTime = max(0, seekTime)

        enqueueSeek(to: seekTime, exact: true)
    }

    /// Fast, keyframe-aligned seek for interactive timeline scrubbing.
    /// A precise seek is issued when the gesture ends.
    func seekForScrubbing(to time: TimeInterval) {
        guard time.isFinite else { return }
        var seekTime = time
        if duration > 0 {
            let maxSeekTime = max(0, duration - 0.05)
            seekTime = min(seekTime, maxSeekTime)
        }
        seekTime = max(0, seekTime)

        enqueueSeek(to: seekTime, exact: false)
    }

    /// Discard obsolete drag targets without interrupting a decoder that is
    /// already working. A final precise seek replaces the pending preview.
    func cancelPendingScrubSeeks() {
        queue.async { [weak self] in self?.seekScheduler.cancelPendingPreview() }
    }

    private func enqueueSeek(to time: Double, exact: Bool) {
        guard time.isFinite else { return }
        queue.async { [weak self] in
            guard let self, self.mpv != nil else { return }
            if let submission = self.seekScheduler.request(.init(time: time, exact: exact)) {
                self.submitSeekLocked(submission)
            }
        }
    }

    /// All scheduler state and submissions share the event/teardown queue.
    private nonisolated func submitSeekLocked(_ submission: MPVSeekScheduler.Submission) {
        guard mpv != nil else { return }
        let args = ["seek", String(submission.request.time),
                    submission.request.exact ? "absolute+exact" : "absolute+keyframes"]
        if let command = commandQueue.enqueue(arguments: args, id: submission.id) {
            submitCommandLocked(command)
        }
        queue.asyncAfter(deadline: .now() + MPVPlaybackPolicy.seekTimeout) { [weak self] in
            guard let self, let mpv = self.mpv,
                  self.seekScheduler.expire(id: submission.id) else { return }
            if let active = self.commandQueue.inFlight {
                mpv_abort_async_command(mpv, active.id)
            }
            self.commandQueue.reset()
            self.logger.warning("MPV seek timed out; discarded pending targets")
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.queue.sync(execute: { self.seekScheduler.lastExpiredID == submission.id }) else { return }
                self.errorStage = .playback
                self.error = MPVPlaybackPolicy.seekTimeoutMessage
            }
        }
    }

    func seekRelative(_ time: TimeInterval) {
        guard time.isFinite else { return }
        commandAsync("seek", args: [String(time), "relative"])
    }

    /// Reads mpv's playback clock directly, serialized with event handling and
    /// teardown. The published `timePos` value is intentionally optimized for
    /// UI observation and can be several update intervals behind the decoder.
    nonisolated func playbackTimeSnapshot() -> TimeInterval? {
        queue.sync {
            guard let mpv else { return nil }
            return doublePropertyLocked(MPVProperty.timePos, context: mpv)
        }
    }

    nonisolated struct VideoOutputSnapshot: Sendable {
        let hardwareDecoder: String?
        let targetPrimaries: String?
        let targetTransfer: String?
        let droppedFrames: Int64?
    }

    /// Lightweight diagnostics for the live-viewer prototype; no pixel readback.
    nonisolated func videoOutputSnapshot() -> VideoOutputSnapshot? {
        queue.sync {
            guard let context = mpv else { return nil }
            func string(_ name: String) -> String? {
                guard let value = mpv_get_property_string(context, name) else { return nil }
                defer { mpv_free(value) }
                return String(cString: value)
            }
            var drops: Int64 = 0
            let status = mpv_get_property(context, "frame-drop-count", MPV_FORMAT_INT64, &drops)
            return VideoOutputSnapshot(hardwareDecoder: string("hwdec-current"),
                targetPrimaries: string("video-target-params/primaries"),
                targetTransfer: string("video-target-params/gamma"),
                droppedFrames: status >= 0 ? drops : nil)
        }
    }

    /// Switch playback direction at runtime. Pass "forward" or "backward".
    /// Backward playback decodes frames forward into the reversal buffer and
    /// emits them in reverse, so the decoder never has to handle a backward
    /// seek — fixes "Missing reference picture" failures on long-GOP files.
    /// Requires `video-reversal-buffer` (and `audio-reversal-buffer`) to have
    /// been set during initialization.
    func setPlayDirection(_ direction: String) {
        commandAsync("set", args: ["play-direction", direction])
    }

    var rate: Float {
        get {
            // Transport reads its latest intent immediately, even while an
            // earlier async speed command is awaiting the decoder's reply.
            requestedRate
        }
        set {
            guard newValue.isFinite, newValue > 0 else { return }
            requestedRate = newValue
            commandAsync("set", args: [MPVProperty.speed, String(newValue)])
        }
    }

    // MARK: - Audio Tracks

    var audioTrackNames: [String] {
        guard mpv != nil else { return [] }

        var names: [String] = []
        let count = getInt(MPVProperty.trackListCount)
        var audioIndex = 0

        for i in 0..<count {
            let typeKey = "track-list/\(i)/type"
            guard let type = getString(typeKey), type == "audio" else { continue }

            let titleKey = "track-list/\(i)/title"
            let langKey = "track-list/\(i)/lang"
            let codecKey = "track-list/\(i)/codec"
            let channelsKey = "track-list/\(i)/demux-channel-count"
            let sampleRateKey = "track-list/\(i)/demux-samplerate"

            var components: [String] = []
            components.append("#\(audioIndex)")
            audioIndex += 1

            if let lang = getString(langKey), !lang.isEmpty {
                components.append(lang.uppercased())
            }

            if let title = getString(titleKey), !title.isEmpty {
                let lang = getString(langKey) ?? ""
                if title.lowercased() != lang.lowercased() {
                    components.append(title)
                }
            }

            if let codec = getString(codecKey), !codec.isEmpty {
                components.append(codec.uppercased())
            }

            let channels = getInt(channelsKey)
            if channels > 0 {
                let channelDesc = formatChannelCount(channels)
                components.append(channelDesc)
            }

            let sampleRate = getInt(sampleRateKey)
            if sampleRate > 0 {
                components.append("\(sampleRate / 1000) kHz")
            }

            components.append(contentsOf: audioTrackRoles(at: i))

            names.append(components.joined(separator: " \u{2022} "))
        }

        return names
    }

    /// Disposition flags mpv 0.42 reports per track, in menu order.
    private func audioTrackRoles(at index: Int) -> [String] {
        let title = getString("track-list/\(index)/title")?.lowercased() ?? ""
        return [
            ("commentary", "Commentary"),
            ("original", "Original"),
            ("visual-impaired", "Audio Description"),
        ].compactMap { flag, label in
            // Skip a role the track title already states.
            guard getFlag("track-list/\(index)/\(flag)"),
                  !title.contains(label.lowercased()) else { return nil }
            return label
        }
    }

    private func formatChannelCount(_ channels: Int) -> String {
        switch channels {
        case 1: return "Mono"
        case 2: return "Stereo"
        case 6: return "5.1"
        case 8: return "7.1"
        default: return "\(channels) ch"
        }
    }

    var audioTrackIndexes: [Int32] {
        guard mpv != nil else { return [] }

        var indexes: [Int32] = []
        let count = getInt(MPVProperty.trackListCount)

        for i in 0..<count {
            let typeKey = "track-list/\(i)/type"
            guard let type = getString(typeKey), type == "audio" else { continue }

            let idKey = "track-list/\(i)/id"
            let trackId = getInt(idKey)
            indexes.append(Int32(trackId))
        }

        return indexes
    }

    var currentAudioTrackIndex: Int32 {
        get {
            Int32(getInt(MPVProperty.aid))
        }
        set {
            guard !isAudioTrackDisabled || newValue == -2 else { return }
            setInt(MPVProperty.aid, Int(newValue))
        }
    }

    /// Diagnostic boundaries: decoder PCM precedes the monitoring filter;
    /// output PCM follows the filter and device-specific remix.
    var decodedAudioChannelCount: Int { getInt("audio-params/channel-count") }
    var outputAudioChannelCount: Int { getInt("audio-out-params/channel-count") }
    var audioOutputDriver: String? { getString("current-ao") }

    private var monoProgrammeGraph = ""

    @discardableResult
    func setMonoProgramme(_ programme: MonoPlaybackProgramme?) -> Bool {
        let graph = programme?.mpvFilterGraph ?? ""
        guard graph != monoProgrammeGraph else { return true }
        guard setProgrammeGraph(isAudioTrackDisabled ? "" : graph) else { return false }
        monoProgrammeGraph = graph
        return true
    }

    private func setProgrammeGraph(_ graph: String) -> Bool {
        guard let mpv else { return false }
        let result = mpv_set_property_string(mpv, "lavfi-complex", graph)
        checkError(result, context: "Mono programme")
        return result >= 0
    }

    func disableAudioTrack() {
        // mpv represents the disabled audio selection as track id -2.
        isAudioTrackDisabled = true
        if !monoProgrammeGraph.isEmpty { _ = setProgrammeGraph("") }
        guard mpv != nil else { return }
        currentAudioTrackIndex = -2
    }

    func enableAudioTrackSelection() {
        isAudioTrackDisabled = false
        if !monoProgrammeGraph.isEmpty { _ = setProgrammeGraph(monoProgrammeGraph) }
    }

    func setAudioChannelRouting(_ routing: AudioChannelRouting) {
        audioChannelRouting = routing
        applyAudioChannelRouting()
    }

    private func applyAudioChannelRouting() {
        if let filter = audioChannelRouting.mpvAudioFilter {
            if command("af", args: ["add", "@amp-channel-route:\(filter)"]) {
                isAudioChannelFilterActive = true
            }
        } else if isAudioChannelFilterActive,
                  command("af", args: ["remove", "@amp-channel-route"]) {
            isAudioChannelFilterActive = false
        }
    }

    // MARK: - Subtitle Tracks

    var subtitleTrackNames: [String] {
        guard mpv != nil else { return [] }

        var names: [String] = []
        let count = getInt(MPVProperty.trackListCount)
        var subIndex = 0

        for i in 0..<count {
            let typeKey = "track-list/\(i)/type"
            guard let type = getString(typeKey), type == "sub" else { continue }

            let titleKey = "track-list/\(i)/title"
            let langKey = "track-list/\(i)/lang"
            let codecKey = "track-list/\(i)/codec"

            var components: [String] = []
            components.append("#\(subIndex)")
            subIndex += 1

            if let lang = getString(langKey), !lang.isEmpty {
                components.append(lang.uppercased())
            }

            if let title = getString(titleKey), !title.isEmpty {
                let lang = getString(langKey) ?? ""
                if title.lowercased() != lang.lowercased() {
                    components.append(title)
                }
            }

            if let codec = getString(codecKey), !codec.isEmpty {
                components.append(codec.uppercased())
            }

            names.append(components.joined(separator: " \u{2022} "))
        }

        return names
    }

    var subtitleTrackIndexes: [Int32] {
        guard mpv != nil else { return [] }

        var indexes: [Int32] = []
        let count = getInt(MPVProperty.trackListCount)

        for i in 0..<count {
            let typeKey = "track-list/\(i)/type"
            guard let type = getString(typeKey), type == "sub" else { continue }

            let idKey = "track-list/\(i)/id"
            let trackId = getInt(idKey)
            indexes.append(Int32(trackId))
        }

        return indexes
    }

    var currentSubtitleTrackIndex: Int32 {
        get {
            Int32(getInt(MPVProperty.sid))
        }
        set {
            setInt(MPVProperty.sid, Int(newValue))
        }
    }

    var isSubtitleVisible: Bool {
        get {
            getInt(MPVProperty.subVisibility) != 0
        }
        set {
            setFlag(MPVProperty.subVisibility, newValue)
        }
    }

    func disableSubtitles() {
        setInt(MPVProperty.sid, 0)
    }

    // MARK: - Chapters

    var chapters: [(time: Double, title: String)] {
        guard mpv != nil else { return [] }
        var result: [(Double, String)] = []
        let count = getInt(MPVProperty.chapterListCount)
        for i in 0..<count {
            let time = getDouble("chapter-list/\(i)/time")
            let title = getString("chapter-list/\(i)/title") ?? "Chapter \(i + 1)"
            result.append((time, title))
        }
        return result
    }

    var editions: [(id: Int, title: String)] {
        guard mpv != nil else { return [] }
        return (0..<getInt(MPVProperty.editionListCount)).map { i in
            let id = getInt("edition-list/\(i)/id")
            let title = getString("edition-list/\(i)/title") ?? ""
            return (id, title.isEmpty ? "Edition \(id + 1)" : title)
        }
    }

    /// MPEG-TS programs and HLS variants switch tracks in place. A Matroska
    /// edition reloads the file, which would start it over, so the reload
    /// returns to the current time and Compare Mode's source B stays aligned.
    func selectEdition(id: Int) {
        pendingSeekAfterLoad = max(0, playbackTimeSnapshot() ?? timePos)
        commandAsync("set", args: [MPVProperty.edition, String(id)])
    }

    // MARK: - Event Handling

    fileprivate nonisolated func readEvents() {
        queue.async { [weak self] in
            guard let self, self.mpv != nil else { return }

            while self.mpv != nil {
                let event = mpv_wait_event(self.mpv, 0)
                guard let pointee = event?.pointee else { break }

                if pointee.event_id == MPV_EVENT_NONE { break }

                switch pointee.event_id {
                case MPV_EVENT_PROPERTY_CHANGE:
                    if let dataPtr = OpaquePointer(pointee.data),
                       let property = UnsafePointer<mpv_event_property>(dataPtr)?.pointee {
                        let propertyName = String(cString: property.name)

                        switch propertyName {
                        case MPVProperty.timePos:
                            if let value = UnsafePointer<Double>(OpaquePointer(property.data))?.pointee {
                                DispatchQueue.main.async { self.timePos = value }
                            }
                        case MPVProperty.duration:
                            if let value = UnsafePointer<Double>(OpaquePointer(property.data))?.pointee {
                                DispatchQueue.main.async { self.duration = value }
                            }
                        case MPVProperty.pause:
                            if let value = UnsafePointer<Int>(OpaquePointer(property.data))?.pointee {
                                DispatchQueue.main.async { self.isPlaying = value == 0 }
                            }
                        case MPVProperty.pausedForCache:
                            if let value = UnsafePointer<Int>(OpaquePointer(property.data))?.pointee {
                                DispatchQueue.main.async { self.isBusy = value != 0 }
                            }
                        case MPVProperty.seekable:
                            if let value = UnsafePointer<Int>(OpaquePointer(property.data))?.pointee {
                                DispatchQueue.main.async { self.isSeekable = value != 0 }
                            }
                        case MPVProperty.eofReached:
                            if let value = UnsafePointer<Int>(OpaquePointer(property.data))?.pointee {
                                DispatchQueue.main.async {
                                    let reachedEOF = value != 0
                                    if reachedEOF {
                                        self.logger.info("EOF reached, pausing at last frame")
                                        self.isPlaying = false
                                    }
                                    self.hasReachedEOF = reachedEOF
                                }
                            }
                        case MPVProperty.videoParamsDw, MPVProperty.videoParamsDh, MPVProperty.videoParamsRotate:
                            // Read all three together — any of them changing means we
                            // need to recompute display dims with rotation applied.
                            let dw = self.getInt(MPVProperty.videoParamsDw)
                            let dh = self.getInt(MPVProperty.videoParamsDh)
                            let rotate = self.getInt(MPVProperty.videoParamsRotate)
                            scalingLogger.info("mpv video-params: dw=\(dw) dh=\(dh) rotate=\(rotate)")
                            if dw > 0, dh > 0 {
                                let normalized = ((rotate % 360) + 360) % 360
                                let swap = (normalized == 90 || normalized == 270)
                                let dispW = swap ? dh : dw
                                let dispH = swap ? dw : dh
                                DispatchQueue.main.async {
                                    self.videoSourceSize = NSSize(width: dispW, height: dispH)
                                    self.videoAspectRatio = CGFloat(dispW) / CGFloat(dispH)
                                    scalingLogger.info("mpv emitted videoSourceSize=\(dispW)x\(dispH) (ratio=\(Double(dispW) / Double(dispH)))")
                                }
                            }
                        case MPVProperty.videoParamsGamma:
                            if property.format == MPV_FORMAT_STRING,
                               let strPtr = UnsafePointer<UnsafeMutablePointer<CChar>>(OpaquePointer(property.data))?.pointee {
                                let gamma = String(cString: strPtr)
                                DispatchQueue.main.async { self.videoGamma = gamma }
                            }
                        case MPVProperty.videoParamsSigPeak:
                            if let value = UnsafePointer<Double>(OpaquePointer(property.data))?.pointee, value > 0 {
                                DispatchQueue.main.async { self.videoSigPeak = value }
                            }
                        case MPVProperty.currentEdition:
                            let value = property.format == MPV_FORMAT_INT64
                                ? UnsafePointer<Int64>(OpaquePointer(property.data)).map { Int($0.pointee) }
                                : nil
                            DispatchQueue.main.async { self.currentEditionID = value }
                        default:
                            break
                        }
                    }

                case MPV_EVENT_SHUTDOWN:
                    self.logger.info("MPV shutdown event received")
                    // Don't call mpv_terminate_destroy here — destroy()
                    // handles full cleanup.  Just exit the event loop.
                    return

                case MPV_EVENT_LOG_MESSAGE:
                    if let msg = UnsafeMutablePointer<mpv_event_log_message>(OpaquePointer(pointee.data)) {
                        // mpv's log fields are documented as non-null, but defend
                        // against malformed events rather than crashing the event loop.
                        let prefix = msg.pointee.prefix.map { String(cString: $0) } ?? "mpv"
                        let level = msg.pointee.level.map { String(cString: $0) } ?? "?"
                        let text = msg.pointee.text.map { String(cString: $0) } ?? ""
                        self.handleLogMessage(prefix: prefix, level: level, text: text)
                    }

                case MPV_EVENT_SEEK:
                    self.seekScheduler.seekStarted()

                case MPV_EVENT_PLAYBACK_RESTART:
                    if let next = self.seekScheduler.playbackRestarted() {
                        self.submitSeekLocked(next)
                    }

                case MPV_EVENT_COMMAND_REPLY:
                    self.completeCommandLocked(id: pointee.reply_userdata, status: pointee.error)

                case MPV_EVENT_SET_PROPERTY_REPLY:
                    if pointee.error < 0 {
                        let message = String(cString: mpv_error_string(pointee.error))
                        self.logger.warning("Asynchronous MPV property update failed: \(message)")
                    }

                case MPV_EVENT_FILE_LOADED:
                    DispatchQueue.main.async {
                        self.logger.info("MPV file loaded")
                        self.isFileLoaded = true
                        // A Matroska edition switch reloads the file without
                        // touching `pause`, so END_FILE's reset is never undone
                        // by a property change.
                        self.isPlaying = !self.getFlag(MPVProperty.pause)
                        // Queued so parsing a large or network file never
                        // blocks the main actor.
                        for path in self.externalSubtitlePaths {
                            self.commandAsync("sub-add", args: [path, "auto"])
                        }
                        if self.pendingSeekAfterLoad > 0 {
                            self.seek(to: self.pendingSeekAfterLoad)
                            self.pendingSeekAfterLoad = 0
                        }
                        if self.startPaused {
                            self.setFlagAsync(MPVProperty.pause, true)
                            self.startPaused = false
                        }
                    }

                case MPV_EVENT_END_FILE:
                    self.seekScheduler.reset()
                    if let dataPtr = OpaquePointer(pointee.data) {
                        let endFile = UnsafePointer<mpv_event_end_file>(dataPtr).pointee
                        if endFile.reason == MPV_END_FILE_REASON_ERROR {
                            let errorMsg = String(cString: mpv_error_string(endFile.error))
                            self.logger.error("MPV end file error: \(errorMsg)")
                            DispatchQueue.main.async {
                                self.errorStage = self.isFileLoaded ? .playback : .loading
                                self.error = errorMsg
                            }
                        }
                    }
                    DispatchQueue.main.async {
                        self.isPlaying = false
                    }

                case MPV_EVENT_START_FILE:
                    self.logger.info("MPV start file event")

                default:
                    break
                }
            }
        }
    }

    // MARK: - Screenshot

    /// Raw pixel data returned by `screenshot-raw`.
    nonisolated struct RawScreenshot: Sendable {
        let data: Data
        let width: Int
        let height: Int
        let stride: Int
        let format: String  // e.g. "bgr0", "rgba64"
        /// Item-relative playback-clock estimate bracketed immediately around
        /// `screenshot-raw`. The uncertainty is half of that clock interval.
        let playbackTime: TimeInterval?
        let playbackTimeUncertainty: TimeInterval?

        /// This is only a memory-layout check. A valid RGB display screenshot
        /// still cannot establish decoder-raster/source-pixel provenance.
        nonisolated static func byteCount(width: Int, height: Int, stride: Int, format: String) -> Int? {
            let bytesPerPixel: Int
            switch format {
            case "bgr0", "bgra", "rgba": bytesPerPixel = 4
            case "rgba64": bytesPerPixel = 8
            default: return nil
            }
            guard width > 0, height > 0, stride > 0,
                  width <= Int.max / bytesPerPixel,
                  stride >= width * bytesPerPixel,
                  height <= Int.max / stride else { return nil }
            return height * stride
        }
    }

    /// Capture MPV's display-processed video image as raw pixels. The `video`
    /// flag excludes overlays, but does not establish source-pixel provenance:
    /// PAR correction and video filters can resample the decoded raster.
    /// Uses `screenshot-raw` via `mpv_command_node` — no libavcodec encoder needed.
    ///
    /// Runs on `queue` so it is serialized against `destroy()`'s
    /// `mpv_terminate_destroy`. Scope capture calls this from a background Task
    /// that `stopCapture()` does not await, so without this serialization a
    /// teardown could free the mpv context mid-command — a use-after-free.
    /// Inside the queue the screenshot either completes before the context is
    /// torn down or observes `mpv == nil` and bails.
    nonisolated func screenshotRaw(scaledToWindow: Bool = false) -> RawScreenshot? {
        queue.sync { screenshotRawLocked(flags: scaledToWindow ? "scaled" : "video") }
    }

    nonisolated struct LoupePreview: Sendable {
        let pixels: RawScreenshot
        let colorEncoding: MPVDecoderRaster.ColorEncoding
    }

    /// A display preview, never decoder-raster proof. Keep scope screenshots on
    /// their existing SDR path. gpu-next's ordinary JPEG-target screenshot is
    /// tone-mapped to sRGB even when screenshot-high-bit-depth is enabled.
    /// PNG's flexible color target plus an explicit RGBA16 request retains HDR
    /// code values; the raw command does not run a PNG encoder.
    nonisolated func loupePreview() -> LoupePreview? {
        queue.sync {
            guard let context = mpv else { return nil }
            func string(_ name: String) -> String? {
                guard let value = mpv_get_property_string(context, name) else { return nil }
                defer { mpv_free(value) }
                return String(cString: value)
            }
            func hdrEncoding() -> MPVDecoderRaster.ColorEncoding? {
                Self.loupeHDRColorEncoding(primaries: string("video-out-params/primaries"),
                                          transfer: string("video-out-params/gamma"))
            }
            guard let encoding = hdrEncoding() else {
                return screenshotRawLocked().map { LoupePreview(pixels: $0, colorEncoding: .sRGB) }
            }
            // This option affects the renderer's screenshot target, not the
            // video surface. Restore it before releasing the queue so
            // another consumer cannot inherit the loupe's HDR capture settings.
            guard let previous = string("screenshot-tag-colorspace") else { return nil }
            defer { mpv_set_property_string(context, "screenshot-tag-colorspace", previous) }
            guard mpv_set_property_string(context, "screenshot-tag-colorspace", "yes") >= 0 else { return nil }
            guard let pixels = screenshotRawLocked(format: "rgba64"), pixels.format == "rgba64",
                  hdrEncoding() == encoding else { return nil }
            return LoupePreview(pixels: pixels, colorEncoding: encoding)
        }
    }

    nonisolated static func loupeHDRColorEncoding(
        primaries: String?, transfer: String?
    ) -> MPVDecoderRaster.ColorEncoding? {
        guard primaries == "bt.2020" else { return nil }
        switch transfer {
        case "pq": return .bt2020PQ
        case "hlg": return .bt2020HLG
        default: return nil
        }
    }

    /// A missing private provider command leaves shipping binaries on display
    /// capture. Probe command-list first to avoid logging unsupported commands
    /// every time the loupe refreshes. Capture never changes options or filters.
    private nonisolated(unsafe) var nativeScopesCapability: Bool?
    private nonisolated(unsafe) var nativeScopesCapabilityFailure: MPVScopeFailure?
    private nonisolated(unsafe) var decoderRasterCapability: Bool?
    private nonisolated(unsafe) var nativeAudioProbeOwner: UUID?
    private nonisolated(unsafe) var nativeAudioProbeHistory: MPVNativeAudioMeterHistory?

    /// The labelled development probe owns no decoder and never replaces the
    /// independently selected source meter. All context access uses this queue.
    nonisolated func beginNativeAudioProbe(owner: UUID) -> Bool {
        guard MPVNativeAudioMeter.filtersAvailable else { return false }
        return queue.sync {
            guard let context = mpv, nativeAudioProbeOwner == nil else { return false }
            guard MPVNativeAudioMeter.command(context, ["af", "pre", MPVNativeAudioMeter.filter]) else { return false }
            nativeAudioProbeOwner = owner
            return true
        }
    }

    nonisolated func readNativeAudioProbe(owner: UUID, channels: Int, sampleRate: Int) async
        -> MPVNativeAudioMeter.Reading? {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self, self.nativeAudioProbeOwner == owner, let context = self.mpv else {
                    continuation.resume(returning: nil)
                    return
                }
                // A new source format starts a new history; the session also
                // resets the probe when its source format changes.
                var history = self.nativeAudioProbeHistory.flatMap {
                    $0.channels == channels && $0.sampleRate == sampleRate ? $0 : nil
                } ?? MPVNativeAudioMeterHistory(channels: channels, sampleRate: sampleRate)
                let reading = MPVNativeAudioMeter.read(context, history: &history)
                self.nativeAudioProbeHistory = history
                continuation.resume(returning: reading)
            }
        }
    }

    nonisolated func endNativeAudioProbe(owner: UUID) {
        queue.sync {
            guard nativeAudioProbeOwner == owner else { return }
            if let context = mpv {
                _ = MPVNativeAudioMeter.command(context, ["af", "remove", "@\(MPVNativeAudioMeter.label)"])
            }
            nativeAudioProbeOwner = nil
            nativeAudioProbeHistory = nil
        }
    }

    nonisolated func decoderRaster() -> MPVDecoderRaster? {
        queue.sync { () -> MPVDecoderRaster? in
            guard let context = mpv else { return nil }
            guard enablesDecoderRasterCandidate else { return nil }
            if decoderRasterCapability == nil {
                var commands = mpv_node()
                let status = mpv_get_property(context, "command-list", MPV_FORMAT_NODE, &commands)
                defer { mpv_free_node_contents(&commands) }
                decoderRasterCapability = status >= 0 && Self.hasDecoderRasterCommand(commands)
            }
            guard decoderRasterCapability == true else { return nil }
            func trackID() -> Int64? {
                var value: Int64 = 0
                return mpv_get_property(context, "vid", MPV_FORMAT_INT64, &value) >= 0 ? value : nil
            }
            let before = trackID()
            let name = strdup("aagedal-decoder-raster")
            defer { free(name) }
            var arguments: [UnsafePointer<CChar>?] = [name.map { UnsafePointer<CChar>($0) }, nil]
            var result = mpv_node()
            let status = arguments.withUnsafeMutableBufferPointer {
                mpv_command_ret(context, $0.baseAddress, &result)
            }
            defer { mpv_free_node_contents(&result) }
            guard status >= 0 else { return nil }
            return MPVDecoderRaster.parse(result, trackBefore: before, trackAfter: trackID())
        }
    }

    /// Revoke the proof as soon as playback/seek/filter state changes, without
    /// waiting for the next asynchronous capture to complete. Missing provider
    /// state is a rejection, never permission to retain the previous proof.
    nonisolated func isDecoderRasterCurrent(pts: TimeInterval, trackID: Int64) -> Bool {
        queue.sync {
            guard let context = mpv, pts.isFinite else { return false }
            var selectedTrack: Int64 = 0
            guard mpv_get_property(context, "vid", MPV_FORMAT_INT64, &selectedTrack) >= 0,
                  selectedTrack == trackID else { return false }
            var paused: Int32 = 0
            guard mpv_get_property(context, "pause", MPV_FORMAT_FLAG, &paused) >= 0, paused == 1 else { return false }
            guard let presentedPTS = doublePropertyLocked("aagedal-decoder-raster-pts", context: context),
                  presentedPTS == pts else { return false }
            return true
        }
    }

    nonisolated func loupeVideoTrackID() -> Int64? {
        queue.sync {
            guard let context = mpv else { return nil }
            var value: Int64 = 0
            guard mpv_get_property(context, "vid", MPV_FORMAT_INT64, &value) >= 0, value > 0 else { return nil }
            return value
        }
    }

    nonisolated static func hasDecoderRasterCommand(_ node: mpv_node) -> Bool {
        guard node.format == MPV_FORMAT_NODE_ARRAY, let list = node.u.list,
              list.pointee.num > 0, let entries = list.pointee.values else { return false }
        for index in 0..<Int(list.pointee.num) {
            let entry = entries[index]
            guard entry.format == MPV_FORMAT_NODE_MAP, let map = entry.u.list,
                  map.pointee.num > 0, let keys = map.pointee.keys,
                  let values = map.pointee.values else { continue }
            for field in 0..<Int(map.pointee.num) {
                guard let key = keys[field], String(cString: key) == "name" else { continue }
                let value = values[field]
                if value.format == MPV_FORMAT_STRING, let name = value.u.string,
                   String(cString: name) == "aagedal-decoder-raster" { return true }
            }
        }
        return false
    }

    /// Must run on `queue`. Touches the mpv context directly.
    private nonisolated func screenshotRawLocked(format: String = "bgr0", flags: String = "video") -> RawScreenshot? {
        guard let mpvCtx = mpv else { return nil }
        let timeBeforeCapture = doublePropertyLocked(MPVProperty.timePos, context: mpvCtx)

        let cmdStr = strdup("screenshot-raw")
        let flagStr = strdup(flags)
        let formatStr = strdup(format)
        defer { free(cmdStr); free(flagStr); free(formatStr) }

        var argNode0 = mpv_node()
        argNode0.format = MPV_FORMAT_STRING
        argNode0.u.string = cmdStr

        var argNode1 = mpv_node()
        argNode1.format = MPV_FORMAT_STRING
        argNode1.u.string = flagStr

        var argNode2 = mpv_node()
        argNode2.format = MPV_FORMAT_STRING
        argNode2.u.string = formatStr

        var argValues = [argNode0, argNode1, argNode2]
        var result = mpv_node()

        let err = argValues.withUnsafeMutableBufferPointer { buf -> Int32 in
            var list = mpv_node_list()
            list.num = 3
            list.values = buf.baseAddress
            list.keys = nil

            return withUnsafeMutablePointer(to: &list) { listPtr -> Int32 in
                var args = mpv_node()
                args.format = MPV_FORMAT_NODE_ARRAY
                args.u.list = listPtr
                return mpv_command_node(mpvCtx, &args, &result)
            }
        }
        let timeAfterCapture = doublePropertyLocked(MPVProperty.timePos, context: mpvCtx)
        let bracketedTime = bracketedPlaybackTime(
            before: timeBeforeCapture,
            after: timeAfterCapture
        )

        defer { mpv_free_node_contents(&result) }

        guard err == 0 else { return nil }
        return Self.rawScreenshot(from: result,
                                  playbackTime: bracketedTime?.time,
                                  playbackTimeUncertainty: bracketedTime?.uncertainty)
    }

    /// Check the libmpv node tags before touching their union storage. Missing
    /// format information must not silently reinterpret arbitrary pixels as
    /// bgr0. Validate dimensions before copying the returned byte array.
    nonisolated static func rawScreenshot(
        from result: mpv_node,
        playbackTime: TimeInterval?,
        playbackTimeUncertainty: TimeInterval?
    ) -> RawScreenshot? {
        guard result.format == MPV_FORMAT_NODE_MAP,
              let resultList = result.u.list,
              resultList.pointee.num > 0,
              let keys = resultList.pointee.keys,
              let values = resultList.pointee.values else { return nil }
        var width: Int?, height: Int?, stride: Int?
        var format: String?
        var byteArray: UnsafeMutablePointer<mpv_byte_array>?
        var seen = Set<String>()
        for i in 0..<Int(resultList.pointee.num) {
            guard let keyPtr = keys[i] else { return nil }
            let key = String(cString: keyPtr)
            let val = values[i]
            if ["w", "h", "stride", "format", "data"].contains(key),
               !seen.insert(key).inserted { return nil }
            switch key {
            case "w", "h", "stride":
                guard val.format == MPV_FORMAT_INT64,
                      let number = Int(exactly: val.u.int64) else { return nil }
                switch key {
                case "w": width = number
                case "h": height = number
                default: stride = number
                }
            case "format":
                guard val.format == MPV_FORMAT_STRING, let string = val.u.string else { return nil }
                format = String(cString: string)
            case "data":
                guard val.format == MPV_FORMAT_BYTE_ARRAY, let array = val.u.ba else { return nil }
                byteArray = array
            default: break
            }
        }
        guard let width, let height, let stride, let format, let byteArray,
              let byteCount = RawScreenshot.byteCount(width: width, height: height, stride: stride, format: format),
              byteArray.pointee.size >= byteCount,
              let bytes = byteArray.pointee.data else { return nil }
        return RawScreenshot(
            data: Data(bytes: bytes, count: byteCount),
            width: width,
            height: height,
            stride: stride,
            format: format,
            playbackTime: playbackTime,
            playbackTimeUncertainty: playbackTimeUncertainty
        )
    }

    private nonisolated func bracketedPlaybackTime(
        before: TimeInterval?,
        after: TimeInterval?
    ) -> (time: TimeInterval, uncertainty: TimeInterval)? {
        guard let before, let after else { return nil }
        return (
            time: max(0, (before + after) / 2),
            uncertainty: abs(after - before) / 2
        )
    }

    /// Reads a property while already serialized on mpv's queue. Keeping the
    /// timestamp read beside `screenshot-raw` avoids using the slower
    /// main-actor-published clock after pixel extraction has completed.
    private nonisolated func doublePropertyLocked(
        _ name: String,
        context: OpaquePointer
    ) -> Double? {
        var value = Double.zero
        let result = mpv_get_property(context, name, MPV_FORMAT_DOUBLE, &value)
        guard result >= 0, value.isFinite else { return nil }
        return max(0, value)
    }

    /// Reads a property's string form while already serialized on mpv's queue.
    private nonisolated func stringPropertyLocked(_ name: String, context: OpaquePointer) -> String? {
        guard let value = mpv_get_property_string(context, name) else { return nil }
        defer { mpv_free(value) }
        return String(cString: value)
    }

    // MARK: - MPV Commands & Properties

    private func commandString(_ cmd: String) {
        guard let mpvCtx = mpv else { return }
        let result = mpv_command_string(mpvCtx, cmd)
        if result < 0 {
            logger.warning("MPV command failed: \(String(cString: mpv_error_string(result)))")
        }
    }

    @discardableResult
    private func command(_ name: String, args: [String] = []) -> Bool {
        guard let mpvCtx = mpv else { return false }

        var strArgs: [String?] = [name] + args
        strArgs.append(nil)

        var cargs = strArgs.map { $0.flatMap { UnsafePointer<CChar>(strdup($0)) } }
        defer {
            for ptr in cargs where ptr != nil {
                free(UnsafeMutablePointer(mutating: ptr!))
            }
        }

        let result = mpv_command(mpvCtx, &cargs)
        if result < 0 {
            logger.warning("MPV command '\(name)' failed: \(String(cString: mpv_error_string(result)))")
            return false
        }
        return true
    }

    @discardableResult
    private func commandAsync(_ name: String, args: [String] = [], requestID: UInt64 = 0) -> Bool {
        guard mpv != nil else { return false }
        queue.async { [weak self] in
            guard let self, self.mpv != nil else { return }
            if let command = self.commandQueue.enqueue(arguments: [name] + args, id: requestID) {
                self.submitCommandLocked(command)
            }
        }
        return true
    }

    private nonisolated func submitCommandLocked(_ command: MPVCommandQueue.Command) {
        guard let mpv else { return }
        var cargs = command.arguments.map { strdup($0).map { UnsafePointer<CChar>($0) } }
        cargs.append(nil)
        defer { for ptr in cargs { if let ptr { free(UnsafeMutablePointer(mutating: ptr)) } } }
        let status = mpv_command_async(mpv, command.id, &cargs)
        if status < 0 {
            completeCommandLocked(id: command.id, status: status)
        }
    }

    private func setFlagAsync(_ name: String, _ value: Bool) {
        commandAsync("set", args: [name, value ? "yes" : "no"])
    }

    private nonisolated func completeCommandLocked(id: UInt64, status: CInt) {
        if id & Self.loadCommandMask != 0 {
            let generation = id & ~Self.loadCommandMask
            if status < 0 {
                let message = String(cString: mpv_error_string(status))
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.mediaLoadGeneration == generation else { return }
                    self.errorStage = .loading
                    self.error = "mpv could not load this file: \(message)"
                }
            }
        } else {
            if status < 0 {
                logger.warning("Asynchronous MPV command failed: \(String(cString: mpv_error_string(status)))")
            }
            if let next = seekScheduler.commandReplied(id: id, succeeded: status >= 0) {
                submitSeekLocked(next)
            }
        }
        if let next = commandQueue.completed(id: id) {
            submitCommandLocked(next)
        }
    }

    private func getDouble(_ name: String) -> Double {
        guard mpv != nil else { return 0.0 }
        var data = Double()
        mpv_get_property(mpv, name, MPV_FORMAT_DOUBLE, &data)
        return data
    }

    private func setDouble(_ name: String, _ value: Double) {
        guard mpv != nil else { return }
        var data = value
        mpv_set_property(mpv, name, MPV_FORMAT_DOUBLE, &data)
    }

    /// Enqueues high-frequency property changes without waiting for mpv's
    /// playback core. libmpv copies `data` before returning, so the stack value
    /// does not need to outlive this call.
    private func setDoubleAsync(_ name: String, _ value: Double) {
        guard let mpvCtx = mpv else { return }
        var data = value
        let result = mpv_set_property_async(mpvCtx, 0, name, MPV_FORMAT_DOUBLE, &data)
        if result < 0 {
            logger.warning("Could not enqueue MPV property '\(name)': \(String(cString: mpv_error_string(result)))")
        }
    }

    private nonisolated func getInt(_ name: String) -> Int {
        guard mpv != nil else { return 0 }
        var data = Int64()
        mpv_get_property(mpv, name, MPV_FORMAT_INT64, &data)
        return Int(data)
    }

    private func getFlag(_ name: String) -> Bool {
        guard mpv != nil else { return false }
        var data = Int32()
        return mpv_get_property(mpv, name, MPV_FORMAT_FLAG, &data) >= 0 && data != 0
    }

    private func setInt(_ name: String, _ value: Int) {
        guard mpv != nil else { return }
        var data = Int64(value)
        mpv_set_property(mpv, name, MPV_FORMAT_INT64, &data)
    }

    private func getString(_ name: String) -> String? {
        guard mpv != nil else { return nil }
        let cstr = mpv_get_property_string(mpv, name)
        defer { mpv_free(cstr) }
        return cstr == nil ? nil : String(cString: cstr!)
    }

    private func setFlag(_ name: String, _ flag: Bool) {
        guard let mpvCtx = mpv else { return }
        var data: Int32 = flag ? 1 : 0
        let result = mpv_set_property(mpvCtx, name, MPV_FORMAT_FLAG, &data)
        if result < 0 {
            logger.warning("setFlag failed: \(String(cString: mpv_error_string(result)))")
        }
    }

    private func checkError(_ status: CInt, context: String = "") {
        if status < 0 {
            let errorMsg = String(cString: mpv_error_string(status))
            if context.isEmpty {
                logger.error("MPV API error: \(errorMsg)")
            } else {
                logger.error("MPV API error [\(context)]: \(errorMsg)")
            }
        }
    }
}

extension MPVPlayer {
    /// Serialized with teardown. Unsupported shipping packages retain capture;
    /// the candidate computes the plots without invoking screenshot-raw.
    nonisolated func nativeScopePlots(width: Int) -> MPVScopePlots? {
        try? nativeScopePlotsResult(width: width).get()
    }

    nonisolated func nativeScopePlotsResult(
        width: Int, waveforms: Set<WaveformMode> = MPVScopePlots.allWaveforms
    ) -> Result<MPVScopePlots, MPVScopeFailure> {
        guard ProcessInfo.processInfo.environment["AAGEDAL_SCOPE_BACKEND"] != "screenshot" else {
            return .failure(MPVScopeFailure(reason: .screenshotOverride))
        }
        guard (64...1440).contains(width) else { return .failure(MPVScopeFailure(reason: .invalidWidth)) }
        return queue.sync { () -> Result<MPVScopePlots, MPVScopeFailure> in
            guard let context = mpv else { return .failure(MPVScopeFailure(reason: .playerUnavailable)) }
            if nativeScopesCapability == nil {
                var node = mpv_node()
                let status = mpv_get_property(context, "command-list", MPV_FORMAT_NODE, &node)
                defer { mpv_free_node_contents(&node) }
                nativeScopesCapabilityFailure = MPVScopePlots.capabilityFailure(status: status, node: node)
                nativeScopesCapability = nativeScopesCapabilityFailure == nil
            }
            guard nativeScopesCapability == true else {
                return .failure(nativeScopesCapabilityFailure ?? MPVScopeFailure(reason: .commandUnavailable))
            }
            if let failure = MPVScopePlots.sourceColorFailure(
                primaries: stringPropertyLocked(MPVProperty.videoParamsPrimaries, context: context),
                transfer: stringPropertyLocked(MPVProperty.videoParamsGamma, context: context)
            ) {
                return .failure(failure)
            }
            var track: Int64 = 0
            let trackStatus = mpv_get_property(context, "vid", MPV_FORMAT_INT64, &track)
            guard trackStatus >= 0 else {
                return .failure(MPVScopeFailure(reason: .initialTrackLookupFailed, status: trackStatus))
            }
            let name = strdup("aagedal-scopes"), size = strdup(String(width))
            let plots = strdup(MPVScopePlots.plotsArgument(waveforms))
            defer { free(name); free(size); free(plots) }
            var args: [UnsafePointer<CChar>?] = [name, size, plots].map { $0.map { UnsafePointer<CChar>($0) } } + [nil]
            var result = mpv_node()
            let status = args.withUnsafeMutableBufferPointer { mpv_command_ret(context, $0.baseAddress, &result) }
            defer { mpv_free_node_contents(&result) }
            var after: Int64 = 0
            guard status >= 0 else { return .failure(MPVScopeFailure(reason: .commandFailed, status: status, expectedTrack: track)) }
            let afterStatus = mpv_get_property(context, "vid", MPV_FORMAT_INT64, &after)
            guard afterStatus >= 0 else {
                return .failure(MPVScopeFailure(reason: .finalTrackLookupFailed, status: afterStatus, expectedTrack: track))
            }
            guard after == track else {
                return .failure(MPVScopeFailure(reason: .trackChanged, expectedTrack: track, actualTrack: after))
            }
            return MPVScopePlots.decodeResult(result, expectedWidth: width, trackID: track, waveforms: waveforms)
        }
    }
}
