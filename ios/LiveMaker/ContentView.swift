import SwiftUI
import AVFoundation
import Photos
import PhotosUI
import UniformTypeIdentifiers
import LiveCore
import CoreImage
import OSLog

// Photos may deliver more than one terminal callback, possibly on different queues.
final class OneShot {
    private let lock = NSLock()
    private var finished = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !finished else { return false }
        finished = true
        return true
    }
}

// The core observation hook can run off the main actor.
final class FrameProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0, total = 0
    func update(_ current: Int, _ total: Int) {
        lock.lock(); defer { lock.unlock() }
        self.current = current; self.total = total
    }
    var diagnostic: String {
        lock.lock(); defer { lock.unlock() }
        return total == 0 ? "0/未知（扫描中）" : "\(current)/\(total)"
    }
}

// Main-actor serialization keeps at most one exact seek in flight.
@MainActor
final class SeekChaser {
    typealias Completion = @MainActor (Bool) -> Void
    private let seek: (CMTime, @escaping Completion) -> Void
    private var ready = false
    private var inFlight = false
    private var target: CMTime?
    private var attempted: CMTime?
    init(seek: @escaping (CMTime, @escaping Completion) -> Void) { self.seek = seek }
    func setReady(_ value: Bool) {
        if value && !ready { attempted = nil }
        ready = value
        chase()
    }
    func request(_ time: CMTime) { target = time; chase() }
    private func chase() {
        guard ready, !inFlight, let target, attempted != target else { return }
        inFlight = true; attempted = target
        seek(target) { [weak self] _ in
            guard let self else { return }
            self.inFlight = false
            self.chase()
        }
    }
}

// Use actual presentation timestamps: nominal-rate rounding alone drifts for
// trimmed, variable-rate and 60fps sources after core's 30fps frame selection.
struct CoverTimeline {
    let frameTimes: [CMTime]
    var times: [Double] { frameTimes.map(\.seconds) }
    init(samples: [CMTime], start: CMTime, duration: Double = 3) {
        var selected: [CMTime] = []
        for pts in samples.sorted(by: { $0 < $1 }) {
            let t = pts - start
            guard t >= .zero, t.seconds < duration else { continue }
            if let last = selected.last, (t - last).seconds < 1.0 / 30 - 0.00001 { continue }
            selected.append(t)
        }
        frameTimes = selected.filter { $0.seconds >= 0.5 }
    }
    func time(nearest seconds: Double) -> CMTime {
        frameTimes.min { abs($0.seconds - seconds) < abs($1.seconds - seconds) } ?? CMTime(seconds: 0.5, preferredTimescale: 60000)
    }
    func snap(_ seconds: Double) -> Double { time(nearest: seconds).seconds }
    static func load(asset: AVAsset, track: AVAssetTrack, trimStart: CMTime) throws -> CoverTimeline {
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: trimStart, duration: CMTime(seconds: 3, preferredTimescale: 60000))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? UIError.text("无法读取封面时间轴") }
        var times: [CMTime] = []
        while let sample = output.copyNextSampleBuffer() {
            guard CMSampleBufferGetTotalSampleSize(sample) > 0 else { continue }
            times.append(CMSampleBufferGetPresentationTimeStamp(sample))
        }
        guard reader.status == .completed else { throw reader.error ?? UIError.text("封面时间轴读取失败") }
        return CoverTimeline(samples: times, start: trimStart)
    }
}

// Own every loading decoder until its synchronous worker has returned. Cancellation
// requests alone are insufficient: drainLoading also joins the worker task.
final class LoadingDecoders: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var reader: AVAssetReader?
    private var generator: AVAssetImageGenerator?
    var diagnostic: String {
        lock.lock(); defer { lock.unlock() }
        return "PTS=\(reader == nil ? 0 : 1) 缩略图=\(generator == nil ? 0 : 1)"
    }
    func cancel() {
        lock.lock(); defer { lock.unlock() }
        cancelled = true
        reader?.cancelReading()
        generator?.cancelAllCGImageGeneration()
    }
    func scan(asset: AVAsset, track: AVAssetTrack, duration: Double) throws -> ([CMTime], [UIImage]) {
        try autoreleasepool {
            let samples: [CMTime] = try autoreleasepool {
                let reader = try AVAssetReader(asset: asset)
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
                output.alwaysCopiesSampleData = false
                reader.add(output)
                lock.lock()
                if cancelled { lock.unlock(); throw CancellationError() }
                self.reader = reader
                // Start under the ownership lock so cancellation cannot precede startReading.
                let started = reader.startReading()
                lock.unlock()
                defer {
                    reader.cancelReading()
                    lock.lock(); self.reader = nil; lock.unlock()
                }
                guard started else { throw reader.error ?? UIError.text("无法读取时间轴") }
                var samples: [CMTime] = []
                while let sample = output.copyNextSampleBuffer() {
                    try Task.checkCancellation()
                    if CMSampleBufferGetTotalSampleSize(sample) > 0 { samples.append(CMSampleBufferGetPresentationTimeStamp(sample)) }
                }
                try Task.checkCancellation()
                guard reader.status == .completed else { throw reader.error ?? UIError.text("时间轴读取失败") }
                return samples
            }
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 120, height: 120)
            generator.requestedTimeToleranceBefore = .positiveInfinity
            generator.requestedTimeToleranceAfter = .positiveInfinity
            lock.lock()
            if cancelled { lock.unlock(); throw CancellationError() }
            self.generator = generator
            lock.unlock()
            defer {
                generator.cancelAllCGImageGeneration()
                lock.lock(); self.generator = nil; lock.unlock()
            }
            var images: [UIImage] = []
            for i in 0..<10 {
                try Task.checkCancellation()
                let time = CMTime(seconds: max(0, duration - 0.05) * Double(i) / 9, preferredTimescale: 60000)
                // Synchronous one-at-a-time requests bound concurrent decoder usage.
                autoreleasepool {
                    if let cg = try? generator.copyCGImage(at: time, actualTime: nil) { images.append(UIImage(cgImage: cg)) }
                }
            }
            try Task.checkCancellation()
            return (samples.sorted { $0 < $1 }, images)
        }
    }
}

// Segment boundaries use source presentation timestamps; the asset end is also a boundary.
struct SegmentSelection {
    let boundaries: [Double]
    var start: Double
    var end: Double
    init(samples: [CMTime], duration: Double) {
        boundaries = Array(Set(samples.map(\.seconds).filter { $0 >= 0 && $0 < duration } + [duration])).sorted()
        end = duration
        start = boundaries.filter { $0 >= max(0, duration - 3) && $0 <= max(0, duration - 1) }.min(by: { abs($0 - max(0, duration - 3)) < abs($1 - max(0, duration - 3)) }) ?? 0
    }
    private func nearest(_ value: Double, low: Double, high: Double) -> Double? {
        boundaries.filter { $0 >= low - 0.000001 && $0 <= high + 0.000001 }.min { abs($0 - value) < abs($1 - value) }
    }
    mutating func resizeLeft(_ seconds: Double) {
        if let value = nearest(seconds, low: max(0, end - 3), high: end - 1) { start = value }
    }
    mutating func resizeRight(_ seconds: Double) {
        if let value = nearest(seconds, low: start + 1, high: min(boundaries.last ?? end, start + 3)) { end = value }
    }
    mutating func move(start seconds: Double) {
        let length = end - start
        guard let value = nearest(seconds, low: 0, high: (boundaries.last ?? end) - length) else { return }
        guard let newEnd = nearest(value + length, low: value + 1, high: min(boundaries.last ?? end, value + 3)) else { return }
        start = value; end = newEnd
    }
}

@MainActor
enum GenerationRetry {
    static func containsMediaReset(_ error: Error) -> Bool {
        var current: NSError? = error as NSError
        for _ in 0..<8 {
            guard let value = current else { break }
            if value.domain == AVFoundationErrorDomain && value.code == -11819 { return true }
            current = value.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }
    static func isResourceError(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        var current: NSError? = error as NSError
        var retryable = false
        // Known transient VideoToolbox resource/session failures, not bad data or unsupported formats.
        let vtCodes = [-12903, -12904, -12907, -12911, -12912, -12913, -12915, -17690, -17691]
        for _ in 0..<8 {
            guard let value = current else { break }
            if value.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError, NSFileReadNoSuchFileError, NSUserCancelledError].contains(value.code) { return false }
            if value.domain == NSURLErrorDomain { return false }
            if value.domain == NSOSStatusErrorDomain && [-43, -50].contains(value.code) { return false }
            if value.domain == AVFoundationErrorDomain && [-11800, -11819, -11839, -11847].contains(value.code) { retryable = true }
            if [NSOSStatusErrorDomain, "VTErrorDomain", "VideoToolboxErrorDomain"].contains(value.domain) {
                if [-12900, -12901, -12902, -12905, -12906, -12908, -12909, -12910, -12914, -12916, -12210, -12211].contains(value.code) { return false }
                if vtCodes.contains(value.code) { retryable = true }
            }
            current = value.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return retryable
    }
    static func run<T>(operation: () async throws -> T, onRetry: (Error) -> Void) async throws -> T {
        do { return try await operation() }
        catch {
            guard !Task.isCancelled, isResourceError(error) else { throw error }
            onRetry(error)
            await Task.yield()
            try Task.checkCancellation()
            return try await operation() // Exactly one retry; a second failure escapes unchanged.
        }
    }
}

@MainActor
final class MakerModel: ObservableObject {
    @Published var video: URL?
    @Published var image: URL?
    @Published var previewPlayer: AVPlayer?
    @Published var imageThumbnail: UIImage?
    @Published var duration = 0.0
    @Published var segmentStart = 0.0
    @Published var segmentEnd = 0.0
    @Published var thumbnails: [UIImage] = []
    @Published var looping = false
    var allFrameTimes: [CMTime] = []
    private var selectingVideo = false
    private var loadingResetRequested = false
    private var loadingDecoders: LoadingDecoders?
    private var loadingTask: Task<([CMTime], [UIImage]), Error>?
    var loadingDiagnostic: String { loadingDecoders?.diagnostic ?? "PTS=0 缩略图=0" }
    func drainLoading() async {
        let task = loadingTask
        loadingDecoders?.cancel()
        task?.cancel()
        _ = await task?.result
        loadingTask = nil
        loadingDecoders = nil
    }
    private var loopObserver: NSObjectProtocol?
    @Published var frame = 0.5
    @Published var lastFrame = 0.5
    @Published var useLast = true
    @Published var source = 0
    @Published var sourceSize = CGSize.zero
    @Published var outputSize = CGSize.zero
    @Published var cropMessage = ""
    @Published var livePhoto: PHLivePhoto?
    @Published var busy = false
    @Published var message = ""
    @Published var errorDetails = ""
    private var previewSuspended = false
    private var rebuildPreviewOnRestore = false
    private var previewRecoveryUsed = false
    private var resetObserver: NSObjectProtocol?
    private(set) var generationTask: Task<Void, Never>?
    private var foreground = true
    private var pendingForegroundRestart = false
    private var foregroundRestartUsed = false
    private var autoRestart = false

    init() {
        resetObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.mediaServicesReset() }
        }
    }
    deinit { if let resetObserver { NotificationCenter.default.removeObserver(resetObserver) } }
    func mediaServicesReset() {
        previewRecoveryUsed = false
        if selectingVideo {
            loadingResetRequested = true
            loadingDecoders?.cancel(); loadingTask?.cancel()
            return
        }
        rebuildPreviewOnRestore = true
        if !previewSuspended { rebuildPreview() }
    }
    private func rebuildPreview() {
        guard let video else { return }
        stopLoop()
        playerStatus = nil; chaser = nil
        previewPlayer?.currentItem?.cancelPendingSeeks()
        previewPlayer?.replaceCurrentItem(with: nil)
        let item = AVPlayerItem(asset: AVURLAsset(url: video))
        item.preferredMaximumResolution = CGSize(width: 1080, height: 1920)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true; player.automaticallyWaitsToMinimizeStalling = false
        previewPlayer = player
        rebuildPreviewOnRestore = false
        attachPreview(player, item: item); refreshFrame()
    }
    func sceneChanged(_ phase: ScenePhase) {
        foreground = phase == .active
        if !foreground, let generationTask {
            if !foregroundRestartUsed { pendingForegroundRestart = true }
            generationTask.cancel()
        }
        resumeAfterForegroundIfNeeded()
    }
    private func resumeAfterForegroundIfNeeded() {
        guard foreground, pendingForegroundRestart, generationTask == nil else { return }
        pendingForegroundRestart = false; foregroundRestartUsed = true; autoRestart = true
        generate()
    }
    private let frameProgress = FrameProgress()
    private var sourceCodec = "未知"
    var generatePair: (LiveRequest, URL) async throws -> LivePair = { request, dir in
        try await makeLivePhoto(request, outputDir: dir)
    }
    var pair: LivePair?
    var outputDirectory: URL?
    var timeline = CoverTimeline(samples: [], start: .zero)
    private var chaser: SeekChaser?
    private var playerStatus: NSKeyValueObservation?
    var firstFrame: Double { timeline.times.first ?? 0.5 }
    var inputDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var trimStart: Double { segmentStart }
    var usable: Bool { video != nil && duration >= 1 && (source == 0 || image != nil) }

    var segmentMessage: String {
        String(format: "原视频 %.2f–%.2f 秒 · %.1f 秒", segmentStart, segmentEnd, segmentEnd - segmentStart)
    }
    var frameMessage: String {
        String(format: "封面 %.2f 秒（原视频 %.2f 秒）", frame, trimStart + frame)
    }
    func stopLoop() {
        looping = false
        previewPlayer?.pause()
        previewPlayer?.currentItem?.forwardPlaybackEndTime = .invalid
        if let loopObserver { NotificationCenter.default.removeObserver(loopObserver) }
        loopObserver = nil
    }
    func toggleLoop() {
        if looping { stopLoop(); refreshFrame(); return }
        guard let player = previewPlayer, let item = player.currentItem else { return }
        looping = true
        item.forwardPlaybackEndTime = CMTime(seconds: segmentEnd, preferredTimescale: 60000)
        loopObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.playSegmentFromStart() }
        }
        playSegmentFromStart()
    }
    private func playSegmentFromStart() {
        guard looping, let player = previewPlayer else { return }
        player.seek(to: CMTime(seconds: segmentStart, preferredTimescale: 60000), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak player] finished in
            Task { @MainActor in if finished && self?.looping == true { player?.play() } }
        }
    }
    func setSegment(start: Double, end: Double, previewEnd: Bool = false) {
        guard !busy else { return }
        stopLoop()
        segmentStart = start; segmentEnd = end
        timeline = CoverTimeline(samples: allFrameTimes, start: CMTime(seconds: start, preferredTimescale: 60000), duration: end - start)
        lastFrame = timeline.times.last ?? 0.5
        frame = lastFrame; useLast = true
        invalidate()
        let target = previewEnd ? (allFrameTimes.last { $0.seconds < end }?.seconds ?? start) : start
        chaser?.request(CMTime(seconds: target, preferredTimescale: 60000))
    }
    func reportError(_ error: Error, message text: String, stage: String) {
        message = text
        errorDetails = liveErrorDiagnostic(error)
        let phase: String
        if let live = error as? LiveError, case let .failure(_, _, failureStage) = live { phase = failureStage }
        else { phase = stage }
        errorDetails += " · 阶段：\(phase)"
        errorDetails += " · 预览脱离=\(previewPlayer?.currentItem == nil) · \(loadingDiagnostic) · 循环=\(looping)"
        errorDetails += String(format: " · 片段 %.3f–%.3f", segmentStart, segmentEnd) + " · 帧进度=\(frameProgress.diagnostic)"
        let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "LiveMaker", category: "generate")
        logger.error("尺寸=\(Int(self.sourceSize.width))×\(Int(self.sourceSize.height)) 时长=\(self.duration) 编码=\(self.sourceCodec, privacy: .public) 阶段=\(phase, privacy: .public) \(self.errorDetails, privacy: .public)")
    }
    private func attachPreview(_ player: AVPlayer, item: AVPlayerItem) {
        let chase = SeekChaser { [weak player] time, completion in
            guard let player else { completion(false); return }
            player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { finished in
                Task { @MainActor in completion(finished) }
            }
        }
        chaser = chase
        playerStatus = item.observe(\.status, options: [.initial, .new]) { [weak self, weak item] _, _ in
            Task { @MainActor in
                guard let self, let item, !self.previewSuspended, self.previewPlayer?.currentItem === item else { return }
                self.chaser?.setReady(item.status == .readyToPlay)
                if item.status == .failed {
                    if !self.previewRecoveryUsed {
                        self.previewRecoveryUsed = true
                        self.rebuildPreview()
                    } else {
                        self.reportError(item.error ?? UIError.text("未知播放器错误"), message: "视频预览失败，请重新选择视频", stage: "预览加载")
                    }
                }
            }
        }
    }
    private func suspendPreview() -> AVPlayerItem? {
        previewSuspended = true
        playerStatus = nil; chaser = nil
        let item = previewPlayer?.currentItem
        previewPlayer?.pause()
        item?.cancelPendingSeeks()
        previewPlayer?.replaceCurrentItem(with: nil)
        return item
    }
    private func restorePreview(_ item: AVPlayerItem?) {
        previewSuspended = false
        if rebuildPreviewOnRestore || item?.status == .failed || previewPlayer?.status == .failed {
            rebuildPreview(); return
        }
        guard let player = previewPlayer, let item else { return }
        player.replaceCurrentItem(with: item)
        attachPreview(player, item: item)
        refreshFrame()
    }
    func invalidate() {
        livePhoto = nil; pair = nil
        if let dir = outputDirectory { try? FileManager.default.removeItem(at: dir) }
        outputDirectory = nil
    }
    func select(_ url: URL, isVideo: Bool) {
        guard !busy else { return }
        stopLoop(); invalidate(); message = ""; errorDetails = ""
        if !isVideo {
            if let image { try? FileManager.default.removeItem(at: image) }
            image = url; imageThumbnail = UIImage(contentsOfFile: url.path); updateCrop(); return
        }
        playerStatus = nil; chaser = nil
        previewPlayer?.pause(); previewPlayer?.replaceCurrentItem(with: nil); previewPlayer = nil
        if let video { try? FileManager.default.removeItem(at: video) }
        previewRecoveryUsed = false; loadingResetRequested = false
        selectingVideo = true
        video = url; duration = 0; thumbnails = []; allFrameTimes = []; busy = true
        Task { [self] in
            defer { busy = false; selectingVideo = false }
            do {
                let asset = AVURLAsset(url: url)
                duration = try await asset.load(.duration).seconds
                guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw UIError.text("没有视频轨") }
                let size = try await track.load(.naturalSize)
                let transform = try await track.load(.preferredTransform)
                let rect = CGRect(origin: .zero, size: size).applying(transform)
                let display = CGSize(width: abs(rect.width), height: abs(rect.height))
                sourceSize = display
                let scale = min(1, 1920 / max(display.width, display.height))
                outputSize = CGSize(width: (display.width * scale / 2).rounded() * 2, height: (display.height * scale / 2).rounded() * 2)
                if let format = try await track.load(.formatDescriptions).first {
                    let codec = CMFormatDescriptionGetMediaSubType(format)
                    sourceCodec = String(bytes: [24, 16, 8, 0].map { UInt8((codec >> $0) & 255) }, encoding: .ascii) ?? "未知"
                }
                let loaded = try await GenerationRetry.run(operation: {
                    let freshAsset = AVURLAsset(url: url)
                    guard let freshTrack = try await freshAsset.loadTracks(withMediaType: .video).first else { throw UIError.text("没有视频轨") }
                    let decoders = LoadingDecoders()
                    self.loadingDecoders = decoders
                    let total = self.duration
                    let task = Task.detached { try decoders.scan(asset: freshAsset, track: freshTrack, duration: total) }
                    self.loadingTask = task
                    do {
                        let value = try await task.value
                        await self.drainLoading()
                        if self.loadingResetRequested { throw NSError(domain: AVFoundationErrorDomain, code: -11819) }
                        return value
                    } catch {
                        await self.drainLoading()
                        if self.loadingResetRequested { throw NSError(domain: AVFoundationErrorDomain, code: -11819, userInfo: [NSUnderlyingErrorKey: error]) }
                        throw error
                    }
                }, onRetry: { _ in self.loadingResetRequested = false })
                self.loadingResetRequested = false
                allFrameTimes = loaded.0; thumbnails = loaded.1
                let selection = SegmentSelection(samples: allFrameTimes, duration: duration)
                segmentStart = selection.start; segmentEnd = selection.end
                timeline = CoverTimeline(samples: allFrameTimes, start: CMTime(seconds: segmentStart, preferredTimescale: 60000), duration: segmentEnd - segmentStart)
                lastFrame = timeline.times.last ?? 0.5
                let item = AVPlayerItem(asset: AVURLAsset(url: url))
                item.preferredMaximumResolution = CGSize(width: 1080, height: 1920)
                let player = AVPlayer(playerItem: item)
                player.isMuted = true
                player.automaticallyWaitsToMinimizeStalling = false
                previewPlayer = player
                attachPreview(player, item: item)
                frame = lastFrame; useLast = true; refreshFrame(); updateCrop()
                if duration < 1 { message = "视频不到 1 秒，不能生成墙纸实况" }
            } catch { reportError(error, message: "打不开视频，请重新选择", stage: "扫描"); video = nil }
        }
    }
    func updateCrop() {
        guard let imageThumbnail, outputSize.height > 0 else { cropMessage = ""; return }
        let ratio = imageThumbnail.size.width / imageThumbnail.size.height
        let target = outputSize.width / outputSize.height
        cropMessage = abs(ratio - target) < 0.001 ? "" : ratio > target ? "会居中裁掉左右一部分" : "会居中裁掉上下一部分"
    }
    func setFrame(_ seconds: Double) {
        guard !busy else { return }
        stopLoop()
        frame = timeline.snap(seconds)
        useLast = false
        invalidate()
        refreshFrame()
    }
    func refreshFrame() {
        guard !previewSuspended else { return }
        let trim = CMTime(seconds: trimStart, preferredTimescale: 60000)
        let relative = timeline.time(nearest: frame)
        chaser?.request(trim + relative)
    }
    func generate() {
        guard !busy, let video, usable else { return }
        guard foreground else { return }
        let restarting = autoRestart
        autoRestart = false
        if !restarting { foregroundRestartUsed = false }
        stopLoop(); invalidate(); busy = true
        message = restarting ? "生成时离开了 App，已自动重新生成" : "正在生成…"; errorDetails = ""
        let oldIdleTimer = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        let previewItem = suspendPreview()
        generationTask = Task {
            defer {
                UIApplication.shared.isIdleTimerDisabled = oldIdleTimer
                busy = false; generationTask = nil
                restorePreview(previewItem)
                resumeAfterForegroundIfNeeded()
            }
            var stage = "扫描"
            do {
                await drainLoading()
                try Task.checkCancellation()
                let cover: CoverSource = source == 1 ? .image(image!) : .frame(seconds: useLast ? nil : frame)
                var request = LiveRequest(videoURL: video, cover: cover, segment: CMTimeRange(start: CMTime(seconds: segmentStart, preferredTimescale: 60000), duration: CMTime(seconds: segmentEnd - segmentStart, preferredTimescale: 60000)))
                request.frameObserverForTesting = { [frameProgress] current, total in frameProgress.update(current, total) }
                let result = try await GenerationRetry.run(operation: {
                    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    self.outputDirectory = dir
                    do {
                        stage = "扫描"
                        self.frameProgress.update(0, 0)
                        try Task.checkCancellation()
                        let pair = try await self.generatePair(request, dir)
                        try Task.checkCancellation()
                        stage = "预览加载"
                        let photo = try await self.loadLivePhoto(pair)
                        try Task.checkCancellation()
                        return (pair, photo)
                    }
                    catch {
                        try? FileManager.default.removeItem(at: dir)
                        self.outputDirectory = nil
                        throw error
                    }
                }, onRetry: { error in
                    if GenerationRetry.containsMediaReset(error) { self.rebuildPreviewOnRestore = true }
                    self.reportError(error, message: "编解码资源暂时不可用，正在重试一次…", stage: "重试前")
                    self.errorDetails = ""
                })
                pair = result.0
                livePhoto = result.1
                message = ([restarting ? "生成时离开了 App，已自动重新生成" : ""] + result.0.warnings).filter { !$0.isEmpty }.joined(separator: "\n")
            } catch {
                if GenerationRetry.containsMediaReset(error) { rebuildPreviewOnRestore = true }
                invalidate()
                if Task.isCancelled { message = pendingForegroundRestart ? "回到 App 后将自动重新生成" : "生成已取消" }
                else { reportError(error, message: "生成失败，请重试或重新选择视频", stage: stage) }
            }
        }
    }
    func loadLivePhoto(_ pair: LivePair) async throws -> PHLivePhoto {
        try await withCheckedThrowingContinuation { continuation in
            let completion = OneShot()
            PHLivePhoto.request(withResourceFileURLs: [pair.imageURL, pair.videoURL], placeholderImage: nil, targetSize: .zero, contentMode: .aspectFit) { photo, info in
                if (info[PHLivePhotoInfoIsDegradedKey] as? Bool) == true { return }
                guard completion.claim() else { return }
                if let photo { continuation.resume(returning: photo) }
                else { continuation.resume(throwing: (info[PHLivePhotoInfoErrorKey] as? NSError) ?? UIError.text("实况配对预览失败，不能保存")) }
            }
        }
    }
    func save() {
        guard let pair, livePhoto != nil else { return }
        busy = true
        Task {
            let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            let canRead = status == .authorized || status == .limited
            let addStatus = canRead ? status : await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard addStatus == .authorized || addStatus == .limited else { message = "请在系统设置中允许添加照片"; busy = false; return }
            var identifier: String?
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    let request = PHAssetCreationRequest.forAsset()
                    let options = PHAssetResourceCreationOptions(); options.shouldMoveFile = false
                    request.addResource(with: .photo, fileURL: pair.imageURL, options: options)
                    request.addResource(with: .pairedVideo, fileURL: pair.videoURL, options: options)
                    identifier = request.placeholderForCreatedAsset?.localIdentifier
                }
                if !canRead {
                    message = "已存入相册，未获读取权限无法确认是否为实况"
                } else if let identifier, let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject {
                    message = asset.mediaSubtypes.contains(.photoLive) ? "已存为实况 ✓" : "存进去了但相册没认成实况"
                } else {
                    message = "已存入相册，未能取回照片，请在相册确认是否为实况"
                }
                invalidate()
            } catch { reportError(error, message: "保存失败，请重试", stage: "保存") }
            busy = false
        }
    }
}

enum UIError: LocalizedError {
    case text(String)
    var errorDescription: String? { if case let .text(text) = self { return text }; return nil }
}

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = MakerModel()
    @State private var picker: Bool?
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    Button("选视频", systemImage: "video.badge.plus") { picker = true }.buttonStyle(.borderedProminent).controlSize(.large)
                    if model.video != nil {
                        Text(String(format: "视频 %.2f 秒 · %d×%d", model.duration, Int(model.sourceSize.width), Int(model.sourceSize.height)))
                        if let player = model.previewPlayer {
                            FramePlayerPreview(player: player).frame(height: 230).clipShape(RoundedRectangle(cornerRadius: 12))
                        }
                        if model.duration > 1 {
                            Text(model.segmentMessage).font(.caption).accessibilityIdentifier("segmentMessage")
                            SegmentFilmstrip(model: model).frame(height: 64)
                            Button(model.looping ? "停止预览" : "▶ 预览片段", action: model.toggleLoop)
                        }
                        Picker("封面来源", selection: $model.source) { Text("视频里的一帧").tag(0); Text("另选图片").tag(1) }.pickerStyle(.segmented)
                        if model.source == 0 {
                            Slider(value: Binding(get: { model.frame }, set: { model.setFrame($0) }), in: model.firstFrame...max(model.firstFrame + 0.001, model.lastFrame), onEditingChanged: { editing in
                                if !editing { model.refreshFrame() }
                            }).accessibilityIdentifier("coverTimeline")
                            HStack { Text(model.frameMessage); Spacer(); Button("最后一帧") { model.stopLoop(); model.invalidate(); model.frame = model.lastFrame; model.useLast = true; model.refreshFrame() } }
                        } else {
                            Button("另选封面图片") { picker = false }.buttonStyle(.bordered)
                            preview(model.imageThumbnail)
                            Text(model.cropMessage).foregroundStyle(.orange)
                        }
                        Text("输出 \(Int(model.outputSize.width))×\(Int(model.outputSize.height))（墙纸要求长边不超过 1920）").font(.footnote)
                        Button("生成", action: model.generate).buttonStyle(.borderedProminent).controlSize(.large).disabled(!model.usable)
                    }
                    if model.busy { ProgressView() }
                    if let photo = model.livePhoto {
                        LivePreview(photo: photo).frame(height: 350).clipShape(RoundedRectangle(cornerRadius: 12))
                        Text("长按预览实况").font(.caption)
                        Button("存到相册", action: model.save).buttonStyle(.borderedProminent).controlSize(.large)
                    }
                    if !model.message.isEmpty { Text(model.message).textSelection(.enabled) }
                    if !model.errorDetails.isEmpty { Text(model.errorDetails).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                }.padding().disabled(model.busy)
            }.navigationTitle("视频转live工具")
        }
        .sheet(isPresented: Binding(get: { picker != nil }, set: { if !$0 { picker = nil } })) {
            MediaPicker(isVideo: picker ?? true) { result, isVideo in
                picker = nil
                switch result { case nil: break; case .success(let url): model.select(url, isVideo: isVideo); case .failure(let error): model.message = error.localizedDescription }
            }
        }
        .task {
#if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("--ui-test-video") {
                do { model.select(try await makeUITestVideo(seconds: 6), isVideo: true) }
                catch { model.message = error.localizedDescription }
            }
#endif
        }
        .onChange(of: scenePhase) { _, phase in model.sceneChanged(phase) }
        .onChange(of: model.source) { _, _ in model.stopLoop(); model.invalidate() }
    }
    @ViewBuilder func preview(_ image: UIImage?) -> some View {
        if let image { Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 270) }
    }
}

struct SegmentFilmstrip: View {
    @ObservedObject var model: MakerModel
    @State private var origin: (Double, Double)?
    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let left = width * model.segmentStart / max(model.duration, 1)
            let right = width * model.segmentEnd / max(model.duration, 1)
            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    ForEach(model.thumbnails.indices, id: \.self) { i in
                        Image(uiImage: model.thumbnails[i]).resizable().scaledToFill()
                            .frame(width: width / CGFloat(max(1, model.thumbnails.count)), height: 52).clipped()
                    }
                }.clipShape(RoundedRectangle(cornerRadius: 6))
                Rectangle().fill(.black.opacity(0.5)).frame(width: left, height: 52).allowsHitTesting(false)
                Rectangle().fill(.black.opacity(0.5)).frame(width: max(0, width - right), height: 52).offset(x: right).allowsHitTesting(false)
                Rectangle().stroke(.yellow, lineWidth: 3).frame(width: max(1, right - left), height: 52).offset(x: left).allowsHitTesting(false)
                Rectangle().fill(.yellow.opacity(0.08)).frame(width: max(1, right - left), height: 52)
                    .contentShape(Rectangle()).highPriorityGesture(drag("move", width: width)).offset(x: left)
                    .accessibilityElement().accessibilityLabel("平移片段").accessibilityIdentifier("segmentMove")
                handle.offset(x: left - 22).gesture(drag("left", width: width)).accessibilityElement().accessibilityLabel("片段起点").accessibilityIdentifier("segmentLeft")
                handle.offset(x: right - 22).gesture(drag("right", width: width)).accessibilityElement().accessibilityLabel("片段终点").accessibilityIdentifier("segmentRight")
            }.frame(height: 64)
        }
    }
    private var handle: some View {
        ZStack { Color.clear; RoundedRectangle(cornerRadius: 3).fill(.yellow).frame(width: 8, height: 52) }
            .frame(width: 44, height: 64).contentShape(Rectangle())
    }
    private func drag(_ part: String, width: Double) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global).onChanged { value in
            if origin == nil { origin = (model.segmentStart, model.segmentEnd) }
            guard let origin else { return }
            var selection = SegmentSelection(samples: model.allFrameTimes, duration: model.duration)
            selection.start = origin.0; selection.end = origin.1
            let delta = value.translation.width / max(width, 1) * model.duration
            if part == "left" { selection.resizeLeft(origin.0 + delta) }
            else if part == "right" { selection.resizeRight(origin.1 + delta) }
            else { selection.move(start: origin.0 + delta) }
            model.setSegment(start: selection.start, end: selection.end, previewEnd: part == "right")
        }.onEnded { _ in origin = nil }
    }
}

final class FramePlayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}
struct FramePlayerPreview: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> FramePlayerView {
        let view = FramePlayerView()
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = player
        return view
    }
    func updateUIView(_ view: FramePlayerView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
    }
    static func dismantleUIView(_ view: FramePlayerView, coordinator: ()) { view.playerLayer.player = nil }
}

struct LivePreview: UIViewRepresentable {
    let photo: PHLivePhoto
    func makeUIView(context: Context) -> PHLivePhotoView { let view = PHLivePhotoView(); view.contentMode = .scaleAspectFit; return view }
    func updateUIView(_ view: PHLivePhotoView, context: Context) {
        if view.livePhoto !== photo { view.livePhoto = photo; view.startPlayback(with: .full) }
    }
}

struct MediaPicker: UIViewControllerRepresentable {
    let isVideo: Bool
    let completion: (Result<URL, Error>?, Bool) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration(); configuration.selectionLimit = 1; configuration.filter = isVideo ? .videos : .images
        let picker = PHPickerViewController(configuration: configuration); picker.delegate = context.coordinator; return picker
    }
    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}
    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: MediaPicker
        init(_ parent: MediaPicker) { self.parent = parent }
        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard let provider = results.first?.itemProvider else { parent.completion(nil, parent.isVideo); return }
            let type = parent.isVideo ? UTType.movie.identifier : UTType.image.identifier
            provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                let result: Result<URL, Error>
                do {
                    guard let url else { throw error ?? UIError.text("无法读取所选文件") }
                    let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(url.pathExtension)
                    try FileManager.default.copyItem(at: url, to: target)
                    result = .success(target)
                } catch { result = .failure(error) }
                DispatchQueue.main.async { self.parent.completion(result, self.parent.isVideo) }
            }
        }
    }
}

#if DEBUG && targetEnvironment(simulator)
// A self-contained simulator input; no access to the user's media library is needed.
func makeUITestVideo(seconds: Double = 1.2, fps: Int = 30) async throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 240])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 160, kCVPixelBufferHeightKey as String: 240])
    writer.add(input)
    guard writer.startWriting() else { throw writer.error ?? UIError.text("测试视频启动失败") }
    writer.startSession(atSourceTime: .zero)
    let context = CIContext()
    let count = Int(seconds * Double(fps))
    for i in 0..<count {
        while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(1)) }
        var buffer: CVPixelBuffer?
        guard let pool = adaptor.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { throw UIError.text("测试视频分配失败") }
        context.render(CIImage(color: CIColor(red: Double(i)/Double(count), green: 0.3, blue: 0.7)), to: buffer)
        guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(i), timescale: Int32(fps))) else { throw writer.error ?? UIError.text("测试视频写入失败") }
    }
    input.markAsFinished(); await writer.finishWriting()
    guard writer.status == .completed else { throw writer.error ?? UIError.text("测试视频失败") }
    return url
}
#endif
