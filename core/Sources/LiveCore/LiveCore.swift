import Foundation
import AVFoundation
import ImageIO
import CoreImage
import VideoToolbox
import OSLog

public enum CoverSource { case frame(seconds: Double?), image(URL) }
public enum CoverFormat { case heic, jpeg }
public struct LiveRequest {
    /// Observation-only test hook; does not affect frame selection or encoding.
    public var frameObserverForTesting: ((Int, Int) -> Void)?
    public var videoURL: URL
    public var cover: CoverSource
    public var maxLongSide: Int
    public var segment: CMTimeRange?
    public var coverFormat: CoverFormat
    public init(videoURL: URL, cover: CoverSource = .frame(seconds: nil), maxLongSide: Int = 1920, coverFormat: CoverFormat = .heic, segment: CMTimeRange? = nil) {
        self.segment = segment; self.videoURL = videoURL; self.cover = cover; self.maxLongSide = maxLongSide; self.coverFormat = coverFormat
    }
}
public struct LivePair {
    public var imageURL: URL, videoURL: URL
    public var identifier: String
    public var segment: CMTimeRange
    public var stillTime: CMTime
    public var size: CGSize
    public var coverWasCropped: Bool
    public var warnings: [String]
}
public enum LiveError: LocalizedError, CustomNSError {
    case message(String)
    case failure(message: String, underlying: NSError, stage: String)
    public var errorDescription: String? {
        switch self { case .message(let text), .failure(let text, _, _): return text }
    }
    public static var errorDomain: String { "LiveCore" }
    public var errorCode: Int { if case .failure = self { return 2 }; return 1 }
    public var errorUserInfo: [String: Any] {
        var info: [String: Any] = [NSLocalizedDescriptionKey: errorDescription ?? "生成失败"]
        if case let .failure(_, error, stage) = self {
            info[NSUnderlyingErrorKey] = error; info["stage"] = stage
        }
        return info
    }
}

/// Keep the original system error and its underlying chain available to callers.
public func liveErrorDiagnostic(_ error: Error) -> String {
    var current = error as NSError
    if let wrapped = error as? LiveError, case let .failure(_, underlying, _) = wrapped { current = underlying }
    var parts: [String] = []
    for _ in 0..<8 {
        parts.append("\(current.domain) \(current.code)")
        guard let next = current.userInfo[NSUnderlyingErrorKey] as? NSError else { break }
        current = next
    }
    return parts.first.map { $0 + (parts.count > 1 ? "（" + parts.dropFirst().joined(separator: " → ") + "）" : "") } ?? ""
}
private final class GenerateContext {
    var stage = "扫描"
    var video = "尺寸/时长/编码未知"
}
public func outputSize(_ size: CGSize, maxLongSide: Int) -> CGSize {
    let scale = min(1, CGFloat(maxLongSide) / max(size.width, size.height))
    return CGSize(width: max(2, (size.width * scale / 2).rounded() * 2), height: max(2, (size.height * scale / 2).rounded() * 2))
}
public func makeLivePhoto(_ req: LiveRequest, outputDir: URL) async throws -> LivePair {
    let context = GenerateContext()
    do { return try await buildPair(req, outputDir: outputDir, diagnostic: context) }
    catch {
        let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "LiveMaker", category: "generate")
        logger.error("\(context.video, privacy: .public) 阶段=\(context.stage, privacy: .public) \(liveErrorDiagnostic(error), privacy: .public)")
        throw LiveError.failure(message: "无法生成实况照片：\(error.localizedDescription)", underlying: error as NSError, stage: context.stage)
    }
}

private func buildPair(_ req: LiveRequest, outputDir: URL, diagnostic: GenerateContext) async throws -> LivePair {
    guard req.maxLongSide >= 2 else { throw LiveError.message("尺寸上限必须至少为 2") }
    if case .frame(let seconds) = req.cover, let seconds, !seconds.isFinite || seconds < 0 { throw LiveError.message("封面时间必须是非负有限数值") }
    try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
    let id = UUID().uuidString
    let base = req.videoURL.deletingPathExtension().lastPathComponent
    let movie = outputDir.appendingPathComponent(base + ".mov")
    let photo = outputDir.appendingPathComponent(base + (req.coverFormat == .heic ? ".heic" : ".jpg"))
    guard !FileManager.default.fileExists(atPath: movie.path), !FileManager.default.fileExists(atPath: photo.path) else { throw LiveError.message("输出文件已存在，请使用新的输出目录") }
    var success = false
    defer { if !success { try? FileManager.default.removeItem(at: movie); try? FileManager.default.removeItem(at: photo) } }
    let asset = AVURLAsset(url: req.videoURL)
    guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw LiveError.message("打不开视频或没有视频轨") }
    let natural = try await track.load(.naturalSize), transform = try await track.load(.preferredTransform)
    let bounds = CGRect(origin: .zero, size: natural).applying(transform)
    // Track transforms use a top-left origin; Core Image uses a bottom-left origin.
    let ciTransform = CGAffineTransform(scaleX: 1, y: -1)
        .concatenating(transform)
        .concatenating(CGAffineTransform(scaleX: 1, y: -1))
    let ciBounds = CGRect(origin: .zero, size: natural).applying(ciTransform)
    let size = outputSize(CGSize(width: abs(bounds.width), height: abs(bounds.height)), maxLongSide: req.maxLongSide)
    let duration = try await asset.load(.duration)
    let formats = try? await track.load(.formatDescriptions)
    let codec = formats?.first.map { CMFormatDescriptionGetMediaSubType($0) } ?? 0
    let codecName = String(bytes: [24, 16, 8, 0].map { UInt8((codec >> $0) & 255) }, encoding: .ascii) ?? "未知"
    diagnostic.video = "尺寸=\(Int(natural.width))×\(Int(natural.height)) 时长=\(duration.seconds) 编码=\(codecName)"
    guard duration.seconds >= 1, duration.seconds.isFinite else { throw LiveError.message("视频不到 1 秒，不能生成墙纸实况") }
    let segment = req.segment ?? CMTimeRange(start: CMTime(seconds: max(0, duration.seconds - 3), preferredTimescale: 60000), duration: CMTime(seconds: min(3, duration.seconds), preferredTimescale: 60000))
    let fps = try await track.load(.nominalFrameRate)
    let tolerance = 1 / Double(fps.isFinite && fps > 0 ? fps : 30)
    guard segment.start.isNumeric, segment.duration.isNumeric,
          segment.start.seconds >= 0, segment.duration.seconds > 0, segment.duration.seconds >= 1 - tolerance,
          segment.duration.seconds <= 3 + tolerance,
          segment.end.seconds <= duration.seconds + 0.00001 else {
        throw LiveError.message("片段必须在视频范围内，时长为 1–3 秒（允许一帧误差）")
    }
    let start = segment.start
    let scan = try AVAssetReader(asset: asset)
    let scanOutput = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    scanOutput.alwaysCopiesSampleData = false
    scan.add(scanOutput)
    scan.timeRange = segment
    guard scan.startReading() else { throw scan.error ?? LiveError.message("读取视频时间轴失败") }
    var presentationTimes: [CMTime] = []
    while let sample = scanOutput.copyNextSampleBuffer() {
        try Task.checkCancellation()
        guard CMSampleBufferGetTotalSampleSize(sample) > 0 else { continue }
        presentationTimes.append(CMSampleBufferGetPresentationTimeStamp(sample))
    }
    guard scan.status == .completed else { throw scan.error ?? LiveError.message("视频时间轴读取失败") }
    // Compressed samples may arrive in decode order (B frames); select in display order.
    var selected: [CMTime] = []
    for pts in presentationTimes.sorted(by: { $0 < $1 }) {
        let t = pts - start
        guard t >= .zero, t < segment.duration else { continue }
        if let last = selected.last, (t - last).seconds < 1.0 / 30 - 0.00001 { continue }
        selected.append(t)
    }
    req.frameObserverForTesting?(0, selected.count)
    guard let last = selected.last else { throw LiveError.message("视频时间轴无有效帧") }
    let requested: Double
    if case let .frame(seconds?) = req.cover { requested = max(0.5, seconds) } else { requested = last.seconds }
    guard let still = selected.filter({ $0.seconds >= 0.5 }).min(by: { abs($0.seconds - requested) < abs($1.seconds - requested) }) else { throw LiveError.message("视频缺少可用封面帧") }
    diagnostic.stage = "读"
    let reader = try AVAssetReader(asset: asset)
    let read = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
    reader.add(read)
    diagnostic.stage = "写"
    let writer = try AVAssetWriter(outputURL: movie, fileType: .mov)
    let ident = AVMutableMetadataItem(); ident.keySpace = .quickTimeMetadata; ident.key = "com.apple.quicktime.content.identifier" as NSString; ident.value = id as NSString; ident.dataType = "com.apple.metadata.datatype.UTF-8"
    writer.metadata = [ident]
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height), AVVideoCompressionPropertiesKey: [AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main_AutoLevel, AVVideoAllowFrameReorderingKey: false, AVVideoMaxKeyFrameIntervalKey: 30, AVVideoMaxKeyFrameIntervalDurationKey: 1], AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]])
    let pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: Int(size.width), kCVPixelBufferHeightKey as String: Int(size.height), kCVPixelBufferIOSurfacePropertiesKey as String: [:]])
    writer.add(input)
    let metadata = try LivePhotoMetadataLayout(writer: writer, video: input)
    guard writer.startWriting() else { throw writer.error ?? LiveError.message("视频写入启动失败") }
    diagnostic.stage = "读"
    guard reader.startReading() else { writer.cancelWriting(); throw reader.error ?? LiveError.message("视频读取启动失败") }
    writer.startSession(atSourceTime: .zero)
    let context = CIContext()
    var times: [CMTime] = []
    do {
        diagnostic.stage = "写/appendStill"
        do { try metadata.appendStill(at: still) }
        catch { throw writer.error ?? error }
        while true {
            diagnostic.stage = "读"
            guard let sample = read.copyNextSampleBuffer() else { break }
            try Task.checkCancellation()
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            let time = pts - start
            guard time >= .zero, time < segment.duration else { continue }
            if let last = times.last, CMTimeGetSeconds(time - last) < 1.0 / 30.0 - 0.00001 { continue }
            guard let source = CMSampleBufferGetImageBuffer(sample) else { continue }
            diagnostic.stage = "写"
            while !input.isReadyForMoreMediaData { if writer.status == .failed { throw writer.error! }; try await Task.sleep(nanoseconds: 1_000_000) }
            var buffer: CVPixelBuffer?
            guard let pool = pixels.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { throw LiveError.message("无法分配视频帧") }
            let image = CIImage(cvPixelBuffer: source).transformed(by: ciTransform).transformed(by: CGAffineTransform(translationX: -ciBounds.minX, y: -ciBounds.minY)).transformed(by: CGAffineTransform(scaleX: size.width / abs(bounds.width), y: size.height / abs(bounds.height)))
            context.render(image, to: buffer, bounds: CGRect(origin: .zero, size: size), colorSpace: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!)
            diagnostic.stage = "写/pixels.append"
            guard pixels.append(buffer, withPresentationTime: time) else { throw writer.error ?? LiveError.message("写入视频帧失败") }
            diagnostic.stage = "写/appendInfo"
            while !metadata.infoInput.isReadyForMoreMediaData { if writer.status == .failed { throw writer.error! }; try await Task.sleep(nanoseconds: 1_000_000) }
            let frameDuration = CMSampleBufferGetDuration(sample)
            do { try metadata.appendInfo(at: time, duration: CMTimeConvertScale(frameDuration.isValid && frameDuration.seconds > 0 ? max(frameDuration, CMTime(value: 1, timescale: 30)) : CMTime(value: 1, timescale: 30), timescale: 600, method: .roundHalfAwayFromZero)) }
            catch { throw writer.error ?? error }
            times.append(time)
            req.frameObserverForTesting?(times.count, selected.count)
        }
        guard reader.status == .completed, !times.isEmpty else { throw reader.error ?? LiveError.message("视频没有可解码的帧") }
        diagnostic.stage = "写"
        input.markAsFinished()
        metadata.infoInput.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? LiveError.message("视频写入失败") }
        diagnostic.stage = "封面"
        var cropped = false
        let cover: CGImage
        switch req.cover {
        case .frame:
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: movie)); generator.appliesPreferredTrackTransform = true; generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
            cover = try generator.copyCGImage(at: still, actualTime: nil)
        case let .image(url):
            guard let ci = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else { throw LiveError.message("无法读取封面图片") }
            let extent = ci.extent, ratio = size.width / size.height
            let cropSize = extent.width / extent.height > ratio ? CGSize(width: extent.height * ratio, height: extent.height) : CGSize(width: extent.width, height: extent.width / ratio)
            cropped = abs(extent.width / extent.height - ratio) > 0.0001
            let rect = CGRect(x: extent.midX - cropSize.width / 2, y: extent.midY - cropSize.height / 2, width: cropSize.width, height: cropSize.height)
            let resized = ci.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY)).transformed(by: CGAffineTransform(scaleX: size.width / rect.width, y: size.height / rect.height))
            guard let image = context.createCGImage(resized, from: CGRect(origin: .zero, size: size), format: .RGBA8, colorSpace: ci.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!) else { throw LiveError.message("封面裁切失败") }; cover = image
        }
        guard let dest = CGImageDestinationCreateWithURL(photo as CFURL, (req.coverFormat == .heic ? "public.heic" : "public.jpeg") as CFString, 1, nil) else { throw LiveError.message("无法建立封面文件") }
        CGImageDestinationAddImage(dest, cover, [kCGImageDestinationLossyCompressionQuality: 0.92, kCGImagePropertyMakerAppleDictionary: ["17": id]] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw LiveError.message("写入封面失败") }
        success = true
        return LivePair(imageURL: photo, videoURL: movie, identifier: id, segment: segment, stillTime: still, size: size, coverWasCropped: cropped, warnings: req.segment == nil && duration.seconds > 3 ? ["原视频 \(duration.seconds) 秒，已截取最后 3 秒"] : [])
    } catch { reader.cancelReading(); writer.cancelWriting(); throw error }
}
