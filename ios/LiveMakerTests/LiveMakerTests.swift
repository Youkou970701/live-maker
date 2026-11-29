import XCTest
import SwiftUI
import PhotosUI
import AVFoundation
import LiveCore
@testable import LiveMaker

final class LiveMakerTests: XCTestCase {
    @MainActor func testChaseCoalescesTwentyTargets() {
        var pending: [SeekChaser.Completion] = []
        var started: [Double] = []
        var active = 0, peak = 0
        let chase = SeekChaser { time, done in
            active += 1; peak = max(peak, active)
            started.append(time.seconds)
            pending.append { finished in active -= 1; done(finished) }
        }
        chase.setReady(true)
        for index in 0..<20 { chase.request(CMTime(value: Int64(index), timescale: 30)) }
        XCTAssertEqual(started, [0])
        pending.removeFirst()(true)
        XCTAssertEqual(started, [0, 19.0 / 30])
        pending.removeFirst()(true)
        XCTAssertEqual(active, 0)
        XCTAssertEqual(peak, 1)
        XCTAssertTrue(pending.isEmpty)
        // Repeated notifications for the displayed frame do not start redundant seeks.
        chase.request(CMTime(value: 19, timescale: 30))
        XCTAssertEqual(started.count, 2)
    }
    @MainActor func testChaseWaitsForReadinessAndHandlesInterruptedSeek() {
        var pending: [SeekChaser.Completion] = []
        var started: [Double] = []
        let chase = SeekChaser { time, done in started.append(time.seconds); pending.append(done) }
        chase.request(CMTime(value: 1, timescale: 1))
        chase.request(CMTime(value: 2, timescale: 1))
        XCTAssertTrue(started.isEmpty)
        chase.setReady(true)
        XCTAssertEqual(started, [2])
        chase.request(CMTime(value: 3, timescale: 1))
        chase.setReady(false)
        pending.removeFirst()(false)
        XCTAssertEqual(started, [2])
        chase.setReady(true)
        XCTAssertEqual(started, [2, 3])
        pending.removeFirst()(false)
        XCTAssertTrue(pending.isEmpty, "Failed seek must not loop forever")
        chase.request(CMTime(value: 4, timescale: 1))
        XCTAssertEqual(started, [2, 3, 4])
        pending.removeFirst()(true)
    }
    func testTimelineSnapsTrimmedSixtyFPSAndClamps() {
        let pts = (0..<300).map { CMTime(value: Int64($0), timescale: 60) }
        let timeline = CoverTimeline(samples: pts, start: CMTime(value: 1203, timescale: 600))
        XCTAssertFalse(timeline.times.isEmpty)
        for pair in zip(timeline.times, timeline.times.dropFirst()) {
            XCTAssertEqual(pair.1 - pair.0, 1.0 / 30, accuracy: 0.00002)
        }
        XCTAssertEqual(timeline.snap(-1), timeline.times.first)
        XCTAssertEqual(timeline.snap(9), timeline.times.last)
        let snapped = timeline.snap(1.234)
        XCTAssertTrue(timeline.times.contains(snapped))
        XCTAssertLessThanOrEqual(abs(snapped - 1.234), 1.0 / 60)
        XCTAssertEqual(timeline.time(nearest: snapped).seconds + 2.005, (snapped + 2.005), accuracy: 0.000001)
    }
    func testTimelineUsesActualFramesForNonIntegerAndVariableRates() {
        let pts = (0..<90).map { CMTime(value: Int64($0 * 1001), timescale: 30000) }
        let timeline = CoverTimeline(samples: pts, start: .zero)
        XCTAssertEqual(timeline.snap(0.5), 0.5005, accuracy: 0.000001)
        let variable = CoverTimeline(samples: [0, 50, 51, 55, 62, 90].map { CMTime(value: Int64($0), timescale: 100) }, start: .zero)
        XCTAssertEqual(variable.times, [0.5, 0.55, 0.62, 0.9])
        XCTAssertEqual(variable.snap(0.59), 0.62)
    }
#if DEBUG && targetEnvironment(simulator)
    @MainActor func testPersistentPlayerSeekMatchesGeneratedCover() async throws {
        try await checkPlayerCover(seconds: 1.2, fps: 30)
    }
    @MainActor func testTrimmedSixtyFPSPlayerMatchesGeneratedCover() async throws {
        try await checkPlayerCover(seconds: 4.5, fps: 60)
    }
    @MainActor private func checkPlayerCover(seconds: Double, fps: Int) async throws {
        let url = try await makeUITestVideo(seconds: seconds, fps: fps)
        let model = MakerModel()
        defer { model.invalidate(); try? FileManager.default.removeItem(at: url) }
        model.select(url, isVideo: true)
        try await waitUntil { !model.busy }
        let player = try XCTUnwrap(model.previewPlayer)
        XCTAssertTrue(player.isMuted)
        XCTAssertFalse(player.automaticallyWaitsToMinimizeStalling)
        for index in 0..<20 { model.setFrame(0.5 + Double(index) * 0.02) }
        let selected = model.frame
        try await waitUntil { abs(player.currentTime().seconds - (model.trimStart + selected)) < 0.0001 }
        XCTAssertTrue(model.previewPlayer === player)
        XCTAssertEqual(player.rate, 0)
        let originalItem = try XCTUnwrap(player.currentItem)
        model.generate()
        XCTAssertTrue(model.busy)
        XCTAssertNil(player.currentItem, "Generation must detach the preview decoder before starting core")
        model.setFrame(1.1)
        model.refreshFrame()
        XCTAssertEqual(model.frame, selected, "Input changes must be ignored during generation")
        try await waitUntil { !model.busy }
        XCTAssertTrue(player.currentItem === originalItem)
        try await waitUntil { abs(player.currentTime().seconds - (model.trimStart + selected)) < 0.0001 }
        let pair = try XCTUnwrap(model.pair, model.message)
        XCTAssertEqual(pair.stillTime.seconds, selected, accuracy: 0.0001)
        XCTAssertNotNil(model.livePhoto)
        XCTAssertTrue(model.previewPlayer === player)
    }
    @MainActor func testFailedGenerationRestoresPlayerAndReportsSystemError() async throws {
        let url = try await makeUITestVideo(seconds: 1.2)
        let model = MakerModel()
        defer { model.invalidate(); try? FileManager.default.removeItem(at: url) }
        model.select(url, isVideo: true)
        try await waitUntil { !model.busy }
        let player = try XCTUnwrap(model.previewPlayer)
        let originalItem = try XCTUnwrap(player.currentItem)
        let selected = model.frame
        model.video = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        model.generate()
        XCTAssertNil(player.currentItem)
        try await waitUntil { !model.busy }
        XCTAssertTrue(player.currentItem === originalItem)
        try await waitUntil { abs(player.currentTime().seconds - selected) < 0.0001 }
        XCTAssertNil(model.pair)
        XCTAssertTrue(model.message.contains("生成失败"))
        XCTAssertTrue(model.errorDetails.contains("AVFoundationErrorDomain"), model.errorDetails)
        XCTAssertTrue(model.errorDetails.contains("-"), model.errorDetails)
        // The same player and source can be used again after a failure.
        model.video = url
        model.generate()
        XCTAssertNil(player.currentItem)
        try await waitUntil { !model.busy }
        XCTAssertNotNil(model.pair, model.message + model.errorDetails)
        XCTAssertTrue(player.currentItem === originalItem)
        XCTAssertTrue(model.errorDetails.isEmpty)
    }
    @MainActor func testPlayerStaysDetachedAcrossRetryAndRestoresAfterBothOutcomes() async throws {
        let url = try await makeUITestVideo(seconds: 1.2)
        let model = MakerModel()
        defer { model.invalidate(); try? FileManager.default.removeItem(at: url) }
        model.select(url, isVideo: true)
        try await waitUntil { !model.busy }
        let player = try XCTUnwrap(model.previewPlayer)
        let item = try XCTUnwrap(player.currentItem)
        let selected = model.frame
        var attempts = 0
        var dirs: [URL] = []
        let transient = NSError(domain: AVFoundationErrorDomain, code: -11839)
        model.generatePair = { request, dir in
            attempts += 1; dirs.append(dir)
            XCTAssertNil(player.currentItem)
            if attempts == 1 {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try Data([1]).write(to: dir.appendingPathComponent("partial"))
                throw transient
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: dirs[0].path))
            return try await makeLivePhoto(request, outputDir: dir)
        }
        model.generate()
        try await waitUntil { !model.busy }
        XCTAssertEqual(attempts, 2)
        XCTAssertNotEqual(dirs[0], dirs[1])
        XCTAssertNotNil(model.pair, model.errorDetails)
        XCTAssertTrue(player.currentItem === item)
        try await waitUntil { abs(player.currentTime().seconds - selected) < 0.0001 }
        attempts = 0
        model.generatePair = { _, _ in
            attempts += 1
            XCTAssertNil(player.currentItem)
            throw transient
        }
        model.generate()
        try await waitUntil { !model.busy }
        XCTAssertEqual(attempts, 2)
        XCTAssertNil(model.pair)
        XCTAssertTrue(player.currentItem === item)
        XCTAssertTrue(model.errorDetails.contains("AVFoundationErrorDomain -11839"))
        try await waitUntil { abs(player.currentTime().seconds - selected) < 0.0001 }
    }
    @MainActor private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<3000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for player or generation")
    }
#endif
    @MainActor func testResourceFailureRetriesOnceAndSucceeds() async throws {
        var attempts = 0, retries = 0
        let error = LiveError.failure(message: "写入失败", underlying: NSError(domain: AVFoundationErrorDomain, code: -11800, userInfo: [NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: -12913)]), stage: "写/appendInfo")
        let value = try await GenerationRetry.run(operation: {
            attempts += 1
            if attempts == 1 { throw error }
            return 42
        }, onRetry: { _ in retries += 1 })
        XCTAssertEqual(value, 42)
        XCTAssertEqual(attempts, 2); XCTAssertEqual(retries, 1)
    }
    @MainActor func testRepeatedResourceFailureStopsAfterTwoAttempts() async {
        var attempts = 0
        let system = NSError(domain: AVFoundationErrorDomain, code: -11847)
        do {
            let _: Int = try await GenerationRetry.run(operation: { attempts += 1; throw system }, onRetry: { _ in })
            XCTFail("Must propagate second failure")
        } catch { XCTAssertTrue((error as NSError) === system) }
        XCTAssertEqual(attempts, 2)
    }
    @MainActor func testPermanentAndCancellationErrorsDoNotRetry() async {
        let missing = NSError(domain: AVFoundationErrorDomain, code: -11800, userInfo: [NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: -43)])
        for error: Error in [missing, NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError), CancellationError()] {
            var attempts = 0
            do {
                let _: Int = try await GenerationRetry.run(operation: { attempts += 1; throw error }, onRetry: { _ in XCTFail("Must not retry") })
                XCTFail("Must throw")
            } catch { }
            XCTAssertEqual(attempts, 1)
        }
        XCTAssertTrue(GenerationRetry.isResourceError(NSError(domain: NSOSStatusErrorDomain, code: -12915)))
        XCTAssertFalse(GenerationRetry.isResourceError(NSError(domain: NSOSStatusErrorDomain, code: -12909)))
        XCTAssertFalse(GenerationRetry.isResourceError(NSError(domain: AVFoundationErrorDomain, code: -11800, userInfo: [NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: -12909)])))
    }
    func testNestedSystemErrorDiagnosticsPreserved() {
        let underlying = NSError(domain: NSOSStatusErrorDomain, code: -12913)
        let system = NSError(domain: AVFoundationErrorDomain, code: -11800, userInfo: [NSUnderlyingErrorKey: underlying])
        let wrapped = LiveError.failure(message: "生成失败", underlying: system, stage: "读")
        XCTAssertEqual(liveErrorDiagnostic(wrapped), "AVFoundationErrorDomain -11800（NSOSStatusErrorDomain -12913）")
        XCTAssertTrue(((wrapped as NSError).userInfo[NSUnderlyingErrorKey] as? NSError) === system)
    }
    func testSegmentSelectionBoundsAndFrameSnapping() {
        let pts = (0..<210).map { CMTime(value: Int64($0), timescale: 30) }
        var selection = SegmentSelection(samples: pts, duration: 7)
        XCTAssertEqual(selection.start, 4)
        XCTAssertEqual(selection.end, 7)
        selection.move(start: 2.012)
        XCTAssertEqual(selection.start, 2)
        XCTAssertEqual(selection.end, 5)
        selection.resizeRight(4.014)
        XCTAssertEqual(selection.end, 4)
        selection.resizeLeft(9)
        XCTAssertEqual(selection.end - selection.start, 1)
        selection.resizeLeft(-9)
        XCTAssertEqual(selection.end - selection.start, 3)
        selection.resizeRight(99)
        XCTAssertLessThanOrEqual(selection.end - selection.start, 3)
        selection.move(start: -99)
        XCTAssertEqual(selection.start, 0)
        selection.move(start: 99)
        XCTAssertEqual(selection.end, 7)
        XCTAssertEqual(SegmentSelection(samples: pts, duration: 2).start, 0)
    }
    func testSparseTimelineMoveDoesNotLeaveInvalidRange() {
        var selection = SegmentSelection(samples: [0, 4, 7].map { CMTime(seconds: $0, preferredTimescale: 600) }, duration: 7)
        selection.move(start: 0)
        XCTAssertEqual(selection.start, 4)
        XCTAssertEqual(selection.end, 7)
    }
    @MainActor func testSegmentChangeResetsCoverAndInvalidatesOutput() {
        let model = MakerModel()
        model.duration = 7
        model.allFrameTimes = (0..<210).map { CMTime(value: Int64($0), timescale: 30) }
        model.frame = 0.7; model.useLast = false
        model.setSegment(start: 2, end: 4)
        XCTAssertEqual(model.frame, 59.0 / 30, accuracy: 0.00001)
        XCTAssertTrue(model.useLast)
        XCTAssertEqual(model.segmentMessage, "原视频 2.00–4.00 秒 · 2.0 秒")
        XCTAssertEqual(model.frameMessage, "封面 1.97 秒（原视频 3.97 秒）")
        XCTAssertNil(model.pair)
        XCTAssertTrue(model.timeline.times.allSatisfy { $0 >= 0.5 && $0 < 2 })
    }
#if DEBUG && targetEnvironment(simulator)
    @MainActor func testSegmentLoopStopsForEditingAndGeneration() async throws {
        let url = try await makeUITestVideo(seconds: 6)
        let model = MakerModel()
        defer { model.stopLoop(); model.invalidate(); try? FileManager.default.removeItem(at: url) }
        model.select(url, isVideo: true)
        try await waitUntil { !model.busy }
        model.setSegment(start: 2, end: 4)
        let player = try XCTUnwrap(model.previewPlayer)
        model.toggleLoop()
        XCTAssertTrue(model.looping)
        XCTAssertEqual(player.currentItem?.forwardPlaybackEndTime.seconds, 4)
        try await waitUntil { player.rate > 0 }
        XCTAssertGreaterThanOrEqual(player.currentTime().seconds, 2)
        model.setFrame(0.7)
        XCTAssertFalse(model.looping)
        XCTAssertEqual(player.rate, 0)
        model.toggleLoop()
        model.setSegment(start: 1, end: 3)
        XCTAssertFalse(model.looping)
        model.toggleLoop()
        model.generate()
        XCTAssertFalse(model.looping)
        XCTAssertNil(player.currentItem)
        try await waitUntil { !model.busy }
        XCTAssertNotNil(model.pair, model.message + model.errorDetails)
        XCTAssertEqual(model.pair?.segment.start.seconds, 1)
        XCTAssertEqual(model.pair?.segment.duration.seconds, 2)
    }
#endif
    func testCompletionOnlyOnceAcrossQueues() {
        let once = OneShot()
        let lock = NSLock()
        var count = 0
        DispatchQueue.concurrentPerform(iterations: 100) { _ in
            if once.claim() { lock.lock(); count += 1; lock.unlock() }
        }
        XCTAssertEqual(count, 1)
    }
    @MainActor func testPickerCancellationIsSilent() {
        var completed = false
        let picker = MediaPicker(isVideo: true) { result, isVideo in
            completed = true
            XCTAssertNil(result)
            XCTAssertTrue(isVideo)
        }
        picker.makeCoordinator().picker(PHPickerViewController(configuration: PHPickerConfiguration()), didFinishPicking: [])
        XCTAssertTrue(completed)
    }
    func testPrivacyDescriptionsPresent() {
        for key in ["NSPhotoLibraryUsageDescription", "NSPhotoLibraryAddUsageDescription"] {
            XCTAssertFalse((Bundle.main.object(forInfoDictionaryKey: key) as? String ?? "").isEmpty)
        }
    }
    @MainActor func testCannotGenerateWithoutInput() {
        let model = MakerModel()
        XCTAssertFalse(model.usable)
        XCTAssertNil(model.livePhoto)
        XCTAssertEqual(model.trimStart, 0)
    }
    @MainActor func testMediaResetRetriesExactlyOnceAndPreservesDiagnostics() async throws {
        let reset = LiveError.failure(message: "重置", underlying: NSError(domain: AVFoundationErrorDomain, code: -11819, userInfo: [NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: -16155)]), stage: "写/appendInfo")
        XCTAssertTrue(GenerationRetry.containsMediaReset(reset))
        var attempts = 0
        let value = try await GenerationRetry.run(operation: {
            attempts += 1
            if attempts == 1 { throw reset }
            return 7
        }, onRetry: { _ in })
        XCTAssertEqual(value, 7)
        XCTAssertEqual(attempts, 2)
        attempts = 0
        do {
            let _: Int = try await GenerationRetry.run(operation: { attempts += 1; throw reset }, onRetry: { _ in })
            XCTFail("Expected second reset to escape")
        } catch {
            XCTAssertTrue(liveErrorDiagnostic(error).contains("-11819"))
            XCTAssertTrue(liveErrorDiagnostic(error).contains("-16155"))
            let model = MakerModel()
            model.reportError(error, message: "失败", stage: "生成")
            XCTAssertTrue(model.errorDetails.contains("写/appendInfo"))
        }
        XCTAssertEqual(attempts, 2)
    }
#if DEBUG && targetEnvironment(simulator)
    @MainActor func testMediaResetNotificationReplacesPlayerAndLayerAndSeeks() async throws {
        let url = try await makeUITestVideo()
        let model = MakerModel()
        defer { model.invalidate(); try? FileManager.default.removeItem(at: url) }
        model.select(url, isVideo: true)
        try await waitUntil { !model.busy }
        let oldPlayer = try XCTUnwrap(model.previewPlayer)
        let previousKey = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).first { $0.isKeyWindow }
        let host = UIHostingController(rootView: PreviewTestHost(model: model))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        if let scene = previousKey?.windowScene { window.windowScene = scene }
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previousKey?.makeKey() }
        host.view.layoutIfNeeded()
        func frameView(_ view: UIView) -> FramePlayerView? {
            if let frame = view as? FramePlayerView { return frame }
            return view.subviews.lazy.compactMap { frameView($0) }.first
        }
        try await waitUntil { frameView(host.view)?.playerLayer.player === oldPlayer }
        let originalLayer = try XCTUnwrap(frameView(host.view)?.playerLayer)
        let selected = model.frame + model.trimStart
        NotificationCenter.default.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        try await waitUntil { model.previewPlayer !== oldPlayer }
        let newPlayer = try XCTUnwrap(model.previewPlayer)
        XCTAssertNil(oldPlayer.currentItem)
        try await waitUntil { frameView(host.view)?.playerLayer.player === newPlayer }
        XCTAssertTrue(frameView(host.view)?.playerLayer === originalLayer, "Update the existing player layer")
        try await waitUntil { abs(newPlayer.currentTime().seconds - selected) < 0.0001 }
    }
    @MainActor func testFailedPreviewItemRestorationReplacesPlayer() async throws {
        let url = try await makeUITestVideo()
        let model = MakerModel()
        defer { model.invalidate(); try? FileManager.default.removeItem(at: url) }
        model.select(url, isVideo: true)
        try await waitUntil { !model.busy }
        let originalPlayer = try XCTUnwrap(model.previewPlayer)
        let selected = model.frame + model.trimStart
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        let failedItem = AVPlayerItem(url: missing)
        originalPlayer.replaceCurrentItem(with: failedItem)
        try await waitUntil { failedItem.status == .failed }
        model.generatePair = { _, _ in throw UIError.text("永久失败") }
        model.generate()
        try await waitUntil { !model.busy }
        let replacement = try XCTUnwrap(model.previewPlayer)
        XCTAssertTrue(replacement !== originalPlayer)
        XCTAssertNil(originalPlayer.currentItem)
        XCTAssertTrue(replacement.currentItem !== failedItem)
        try await waitUntil { abs(replacement.currentTime().seconds - selected) < 0.0001 }
    }
    @MainActor func testResetFailureRebuildsPreviewAndUsesFreshAttempts() async throws {
        let url = try await makeUITestVideo()
        let model = MakerModel()
        defer { model.invalidate(); try? FileManager.default.removeItem(at: url) }
        model.select(url, isVideo: true)
        try await waitUntil { !model.busy }
        let player = try XCTUnwrap(model.previewPlayer)
        var dirs: [URL] = []
        model.generatePair = { _, dir in
            XCTAssertNil(player.currentItem)
            dirs.append(dir)
            throw LiveError.failure(message: "重置", underlying: NSError(domain: AVFoundationErrorDomain, code: -11819), stage: "读")
        }
        model.generate()
        try await waitUntil { !model.busy }
        XCTAssertEqual(dirs.count, 2)
        XCTAssertNotEqual(dirs.first, dirs.last)
        XCTAssertTrue(model.previewPlayer !== player)
        XCTAssertTrue(model.errorDetails.contains("-11819"))
        XCTAssertTrue(model.errorDetails.contains("阶段：读"))
    }
    @MainActor func testBackgroundCancellationRestartsOnceAndRestoresIdleTimer() async throws {
        let url = try await makeUITestVideo()
        let model = MakerModel()
        let originalIdle = UIApplication.shared.isIdleTimerDisabled
        defer { UIApplication.shared.isIdleTimerDisabled = originalIdle; model.invalidate(); try? FileManager.default.removeItem(at: url) }
        UIApplication.shared.isIdleTimerDisabled = false
        model.select(url, isVideo: true)
        try await waitUntil { !model.busy }
        var attempts = 0
        var cancellations = 0
        model.generatePair = { _, _ in
            attempts += 1
            do { try await Task.sleep(for: .seconds(20)) }
            catch { cancellations += 1; throw error }
            throw UIError.text("测试不应执行到此")
        }
        model.generate()
        XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)
        try await waitUntil { attempts == 1 }
        model.sceneChanged(.background)
        try await waitUntil { !model.busy }
        XCTAssertEqual(cancellations, 1)
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
        model.sceneChanged(.active)
        try await waitUntil { attempts == 2 }
        XCTAssertTrue(model.message.contains("自动重新生成"))
        XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)
        model.sceneChanged(.background)
        try await waitUntil { !model.busy }
        model.sceneChanged(.active)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(attempts, 2, "Only one foreground restart is allowed")
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
        // Preserve a pre-existing idle-timer override too.
        UIApplication.shared.isIdleTimerDisabled = true
        model.generatePair = { _, _ in throw UIError.text("永久失败") }
        model.generate()
        try await waitUntil { !model.busy }
        XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)
    }
#endif

#if DEBUG && targetEnvironment(simulator)
    func testLoadingDecodersDrainAndCancellation() async throws {
        let url = try await makeUITestVideo()
        defer { try? FileManager.default.removeItem(at: url) }
        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .video).first!
        let decoders = LoadingDecoders()
        let loaded = try await Task.detached { try decoders.scan(asset: asset, track: track, duration: 1.2) }.value
        XCTAssertFalse(loaded.0.isEmpty)
        XCTAssertEqual(loaded.1.count, 10)
        XCTAssertEqual(decoders.diagnostic, "PTS=0 缩略图=0")
        decoders.cancel()
        do {
            _ = try await Task.detached { try decoders.scan(asset: asset, track: track, duration: 1.2) }.value
            XCTFail("Cancelled decoder owner must not start work")
        } catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(decoders.diagnostic, "PTS=0 缩略图=0")
    }

#endif

}

#if DEBUG && targetEnvironment(simulator)
private struct PreviewTestHost: View {
    @ObservedObject var model: MakerModel
    var body: some View {
        if let player = model.previewPlayer {
            FramePlayerPreview(player: player).frame(width: 300, height: 220)
        }
    }
}
#endif
