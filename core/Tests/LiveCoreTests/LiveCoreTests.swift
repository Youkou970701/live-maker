import XCTest
import AVFoundation
import CoreImage
import ImageIO
@testable import LiveCore

final class LiveCoreTests: XCTestCase {
    func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    // Motion JPEG accepts odd pixel dimensions, so this exercises the real decoder,
    // rather than silently rounding the source fixture before conversion.
    func video(in dir: URL, width: Int = 321, height: Int = 641, fps: Int = 30, seconds: Double = 2, rotate: Bool = false, degrees: Int? = nil, audio: Bool = false, bFrames: Bool = false, indexed: Bool = false) async throws -> URL {
        let url = dir.appendingPathComponent(UUID().uuidString + ".mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: (bFrames ? AVVideoCodecType.h264 : AVVideoCodecType.jpeg), AVVideoWidthKey: width, AVVideoHeightKey: height])
        let angle = degrees ?? (rotate ? 90 : 0)
        switch angle {
        case 90: input.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: CGFloat(height), ty: 0)
        case 180: input.transform = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: CGFloat(width), ty: CGFloat(height))
        case 270: input.transform = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: CGFloat(width))
        default: break
        }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height, kCVPixelBufferIOSurfacePropertiesKey as String: [:]])
        writer.add(input); XCTAssertTrue(writer.startWriting()); writer.startSession(atSourceTime: .zero)
        let context = CIContext()
        for i in 0..<Int(seconds * Double(fps)) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            var buffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer), kCVReturnSuccess)
            // Distinct brightness over time detects accidental trimming of the start.
            let v = CGFloat(i) / CGFloat(max(1, Int(seconds * Double(fps)) - 1))
            var image = CIImage(color: CIColor(red: v, green: 0.2, blue: 0.4)).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
            if indexed {
                image = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
                for bit in 0..<8 where (i & (1 << bit)) != 0 {
                    image = CIImage(color: .white).cropped(to: CGRect(x: bit * width / 8, y: 0, width: width / 8, height: height)).composited(over: image)
                }
            }
            if degrees != nil {
                // Independently place the stored red patch so display rotation puts it at top-left.
                let w = CGFloat(width), h = CGFloat(height)
                let rect: CGRect
                switch angle {
                case 90: rect = CGRect(x: 0, y: 0, width: w / 3, height: h / 3)
                case 180: rect = CGRect(x: 2*w/3, y: 0, width: w/3, height: h/3)
                case 270: rect = CGRect(x: 2*w/3, y: 2*h/3, width: w/3, height: h/3)
                default: rect = CGRect(x: 0, y: 2*h/3, width: w/3, height: h/3)
                }
                image = CIImage(color: .red).cropped(to: rect).composited(over: CIImage(color: .blue).cropped(to: CGRect(x: 0, y: 0, width: w, height: h)))
            }
            context.render(image, to: buffer!)
            XCTAssertTrue(adaptor.append(buffer!, withPresentationTime: CMTime(value: Int64(i), timescale: Int32(fps))))
        }
        input.markAsFinished(); await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")
        guard audio else { return url }
        let wav = dir.appendingPathComponent(UUID().uuidString + ".wav")
        let rate = 8000, count = Int(seconds * 8000)
        var data = Data()
        func word(_ n: UInt16) { var x = n.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
        func dword(_ n: UInt32) { var x = n.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
        data.append(Data("RIFF".utf8)); dword(UInt32(36 + count * 2)); data.append(Data("WAVEfmt ".utf8)); dword(16); word(1); word(1); dword(UInt32(rate)); dword(UInt32(rate * 2)); word(2); word(16); data.append(Data("data".utf8)); dword(UInt32(count * 2)); data.append(Data(repeating: 0, count: count * 2)); try data.write(to: wav)
        let composition = AVMutableComposition()
        let asset = AVURLAsset(url: url), sound = AVURLAsset(url: wav)
        let sourceVideo = try await track(asset)
        let sourceAudio = try await track(sound, .audio)
        let destVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
        try destVideo.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(seconds: seconds, preferredTimescale: 600)), of: sourceVideo, at: .zero)
        destVideo.preferredTransform = try await sourceVideo.load(.preferredTransform)
        try composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(seconds: seconds, preferredTimescale: 600)), of: sourceAudio, at: .zero)
        let out = dir.appendingPathComponent(UUID().uuidString + ".mov")
        let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)!
        try await exporter.export(to: out, as: .mov)
        return out
    }
    func track(_ asset: AVAsset, _ type: AVMediaType = .video) async throws -> AVAssetTrack {
        let tracks = try await asset.loadTracks(withMediaType: type); return try XCTUnwrap(tracks.first)
    }
    func frames(_ url: URL) async throws -> [CMSampleBuffer] {
        let asset = AVURLAsset(url: url)
        let track = try await track(asset)
        let reader = try AVAssetReader(asset: asset), out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(out); XCTAssertTrue(reader.startReading())
        var result: [CMSampleBuffer] = []
        while let sample = out.copyNextSampleBuffer() { if CMSampleBufferGetDataBuffer(sample) != nil { result.append(sample) } }
        XCTAssertEqual(reader.status, .completed)
        return result
    }
    func image(_ url: URL) throws -> CGImage { try XCTUnwrap(CGImageSourceCreateImageAtIndex(XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil)), 0, nil)) }
    func pixels(_ image: CGImage) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        bytes.withUnsafeMutableBytes { raw in
            let context = CGContext(data: raw.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }; return bytes
    }
    func checkPair(_ pair: LivePair) async throws {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(pair.imageURL as CFURL, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        XCTAssertEqual((props[kCGImagePropertyMakerAppleDictionary as String] as? [String: Any])?["17"] as? String, pair.identifier)
        let asset = AVURLAsset(url: pair.videoURL)
        let metadata = try await asset.load(.metadata)
        let identifier = try XCTUnwrap(metadata.first { ($0.key as? String) == "com.apple.quicktime.content.identifier" })
        let identifierValue = try await identifier.load(.stringValue)
        XCTAssertEqual(identifierValue, pair.identifier)
        let video = try await track(asset)
        let size = try await video.load(.naturalSize), transform = try await video.load(.preferredTransform)
        XCTAssertEqual(size, pair.size); XCTAssertEqual(transform, .identity)
        XCTAssertEqual(Int(size.width) % 2, 0); XCTAssertEqual(Int(size.height) % 2, 0)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertTrue(audioTracks.isEmpty)
        let formats = try await video.load(.formatDescriptions)
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(formats[0]), kCMVideoCodecType_HEVC)
        let extensions = try XCTUnwrap(CMFormatDescriptionGetExtensions(formats[0])) as NSDictionary
        XCTAssertEqual(extensions[kCMFormatDescriptionExtension_ColorPrimaries] as? String, "ITU_R_709_2")
        XCTAssertEqual(extensions[kCMFormatDescriptionExtension_TransferFunction] as? String, "ITU_R_709_2")
        XCTAssertEqual(extensions[kCMFormatDescriptionExtension_YCbCrMatrix] as? String, "ITU_R_709_2")
        let atoms = try XCTUnwrap(extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] as? [String: Any])
        let hvcc = try XCTUnwrap(atoms["hvcC"] as? Data)
        XCTAssertEqual(hvcc[1] & 0x1f, 1, "HEVC general_profile_idc 必须是 Main")
        let samples = try await frames(pair.videoURL)
        var lastKey = 0
        for (index, sample) in samples.enumerated() {
            let pts = CMSampleBufferGetPresentationTimeStamp(sample), dts = CMSampleBufferGetDecodeTimeStamp(sample)
            XCTAssertTrue(!dts.isValid || abs(dts.seconds - pts.seconds) < 0.00001)
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[String: Any]]
            if attachments?.first?[kCMSampleAttachmentKey_NotSync as String] as? Bool != true { XCTAssertLessThanOrEqual(index - lastKey, 30); lastKey = index }
        }
        let metaTracks = try await asset.loadTracks(withMediaType: .metadata)
        XCTAssertEqual(metaTracks.count, 2)
        var infoCount = 0, stillCount = 0
        for track in metaTracks {
            let refs = try await track.loadAssociatedTracks(ofType: .metadataReferent)
            XCTAssertTrue(refs.contains { $0.trackID == video.trackID })
            let reader = try AVAssetReader(asset: asset), output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            reader.add(output); let adaptor = AVAssetReaderOutputMetadataAdaptor(assetReaderTrackOutput: output); XCTAssertTrue(reader.startReading())
            while let group = adaptor.nextTimedMetadataGroup() {
                if let item = group.items.first(where: { $0.identifier?.rawValue.hasSuffix("still-image-time") == true }) {
                    stillCount += 1
                    XCTAssertEqual((item.value as? NSNumber)?.intValue, -1)
                    XCTAssertEqual(group.items.count, 2)
                    XCTAssertEqual(group.timeRange.start.seconds, pair.stillTime.seconds, accuracy: 1.0 / 600)
                    XCTAssertEqual(group.timeRange.duration.seconds, 1.0 / 600, accuracy: 0.00001)
                    var expected = Data()
                    for n: Double in [1,0,0,0,1,0,0,0,1] { var bits = n.bitPattern.bigEndian; withUnsafeBytes(of: &bits) { expected.append(contentsOf: $0) } }
                    // The matrix dtyp is opaque to AVMetadataItem on some OS
                    // versions. Verify the bytes of the stored sample directly.
                    let rawReader = try AVAssetReader(asset: asset)
                    let rawOutput = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
                    rawReader.add(rawOutput); XCTAssertTrue(rawReader.startReading())
                    var rawBlock: CMBlockBuffer?
                    while let rawSample = rawOutput.copyNextSampleBuffer() { if let b = CMSampleBufferGetDataBuffer(rawSample) { rawBlock = b; break } }
                    let block = try XCTUnwrap(rawBlock)
                    var bytes = Data(count: CMBlockBufferGetDataLength(block))
                    let status = bytes.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
                    XCTAssertEqual(status, noErr)
                    XCTAssertEqual(bytes.count, 9 + 8 + 72)
                    XCTAssertEqual(bytes[8], 255)
                    XCTAssertEqual(bytes.suffix(72), expected)
                } else { infoCount += 1 }
            }
        }
        XCTAssertEqual(stillCount, 1); XCTAssertEqual(infoCount, samples.count)
    }
    func testAsymmetricDisplayDirections() async throws {
        let dir = try directory()
        for angle in [0, 90, 180, 270] {
            let source = try await video(in: dir, width: 240, height: 160, degrees: angle)
            let pair = try await makeLivePhoto(LiveRequest(videoURL: source), outputDir: dir.appendingPathComponent("out\(angle)"))
            try await checkPair(pair)
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: pair.videoURL))
            for time in [0.0, pair.stillTime.seconds] {
                let frame = try generator.copyCGImage(at: CMTime(seconds: time, preferredTimescale: 600), actualTime: nil)
                try assertTopLeftRed(frame, angle: angle)
            }
            try assertTopLeftRed(image(pair.imageURL), angle: angle)
        }
    }
    func assertTopLeftRed(_ image: CGImage, angle: Int) throws {
        // Explicit top-left raster coordinates, independent of the conversion transform.
        let data = pixels(image)
        for (x, y, red) in [(1, 1, true), (5, 1, false), (1, 5, false), (5, 5, false)] {
            let offset = ((image.height * y / 6) * image.width + image.width * x / 6) * 4
            if red { XCTAssertGreaterThan(data[offset], 200, "angle \(angle)"); XCTAssertLessThan(data[offset+2], 50) }
            else { XCTAssertLessThan(data[offset], 50, "angle \(angle)"); XCTAssertGreaterThan(data[offset+2], 200) }
        }
    }
    func testSizePolicy() {
        for source in [CGSize(width: 1290, height: 2796), CGSize(width: 1080, height: 2340)] { XCTAssertEqual(outputSize(source, maxLongSide: 1920), CGSize(width: 886, height: 1920)) }
        XCTAssertEqual(outputSize(CGSize(width: 500, height: 1000), maxLongSide: 1920), CGSize(width: 500, height: 1000))
    }
    func testRotatedOddAudioAndDefaultCover() async throws {
        let dir = try directory(), source = try await video(in: dir, rotate: true, audio: true)
        let pair = try await makeLivePhoto(LiveRequest(videoURL: source), outputDir: dir.appendingPathComponent("out"))
        try await checkPair(pair)
        XCTAssertLessThan(abs(pair.size.width / pair.size.height / (641.0 / 321) - 1), 0.005)
        let samples = try await frames(pair.videoURL)
        XCTAssertEqual(pair.stillTime.seconds, CMSampleBufferGetPresentationTimeStamp(samples.last!).seconds, accuracy: 1.0 / 30)
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: pair.videoURL)); generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
        let frame = try generator.copyCGImage(at: pair.stillTime, actualTime: nil)
        let a = pixels(try image(pair.imageURL)), b = pixels(frame)
        let delta = zip(a,b).enumerated().filter { $0.offset % 4 != 3 }.map { abs(Int($0.element.0) - Int($0.element.1)) }.reduce(0,+)
        XCTAssertLessThan(Double(delta) / Double(frame.width * frame.height * 3), 3)
    }
    func testExplicitFramesAndJPEG() async throws {
        let dir = try directory(), source = try await video(in: dir)
        for (index, time) in [0.2, 1.0].enumerated() {
            let pair = try await makeLivePhoto(LiveRequest(videoURL: source, cover: .frame(seconds: time), coverFormat: .jpeg), outputDir: dir.appendingPathComponent("out\(index)"))
            XCTAssertEqual(pair.stillTime.seconds, max(0.5, time), accuracy: 1.0 / 30)
            try await checkPair(pair)
        }
    }
    func testSixtyFPS() async throws {
        let dir = try directory(), source = try await video(in: dir, fps: 60)
        let pair = try await makeLivePhoto(LiveRequest(videoURL: source), outputDir: dir.appendingPathComponent("out"))
        let track = try await track(AVURLAsset(url: pair.videoURL))
        let fps = try await track.load(.nominalFrameRate)
        XCTAssertEqual(fps, 30, accuracy: 0.01)
        try await checkPair(pair)
    }
    func testTrimAndRejectShort() async throws {
        let dir = try directory(), long = try await video(in: dir, seconds: 4)
        let pair = try await makeLivePhoto(LiveRequest(videoURL: long), outputDir: dir.appendingPathComponent("long"))
        let duration = try await AVURLAsset(url: pair.videoURL).load(.duration)
        XCTAssertEqual(duration.seconds, 3, accuracy: 1.0 / 30)
        XCTAssertFalse(pair.warnings.isEmpty)
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: pair.videoURL))
        let first = pixels(try generator.copyCGImage(at: .zero, actualTime: nil))
        let red = stride(from: 0, to: first.count, by: 4).map { Double(first[$0]) }.reduce(0,+) / Double(first.count / 4)
        XCTAssertGreaterThan(red, 45); XCTAssertLessThan(red, 90)
        let short = try await video(in: dir, seconds: 0.6)
        do { _ = try await makeLivePhoto(LiveRequest(videoURL: short), outputDir: dir.appendingPathComponent("short")); XCTFail("必须拒绝小于一秒的视频") } catch { XCTAssertFalse(error.localizedDescription.isEmpty) }
    }
    func testExternalCoverCropAndOrientation() async throws {
        let dir = try directory(), source = try await video(in: dir, width: 180, height: 390)
        // Stored landscape HEIC with EXIF rotation becomes portrait 9:16.
        let cover = dir.appendingPathComponent("cover.heic")
        let image = CIContext().createCGImage(CIImage(color: CIColor(red: 0.8, green: 0.3, blue: 0.1)), from: CGRect(x: 0, y: 0, width: 320, height: 180))!
        let dest = CGImageDestinationCreateWithURL(cover as CFURL, "public.heic" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, [kCGImagePropertyOrientation: 6] as CFDictionary); XCTAssertTrue(CGImageDestinationFinalize(dest))
        let pair = try await makeLivePhoto(LiveRequest(videoURL: source, cover: .image(cover)), outputDir: dir.appendingPathComponent("out"))
        XCTAssertTrue(pair.coverWasCropped)
        let result = try self.image(pair.imageURL)
        XCTAssertEqual(CGSize(width: result.width, height: result.height), pair.size)
        try await checkPair(pair)
    }
    func testSelectedSegmentFramesAndCovers() async throws {
        let dir = try directory()
        for rotated in [false, true] {
            let source = try await video(in: dir, width: 160, height: 240, seconds: 7, rotate: rotated, bFrames: rotated, indexed: true)
            if rotated {
                let compressed = try await frames(source)
                XCTAssertTrue(compressed.contains { sample in
                    let pts = CMSampleBufferGetPresentationTimeStamp(sample), dts = CMSampleBufferGetDecodeTimeStamp(sample)
                    return dts.isNumeric && abs(pts.seconds - dts.seconds) > 0.0001
                }, "旋转素材必须实际包含重排序帧")
            }
            let range = CMTimeRange(start: CMTime(value: 2, timescale: 1), duration: CMTime(value: 2, timescale: 1))
            for (index, requested) in [nil, 0.2, 1.0].enumerated() {
                let pair = try await makeLivePhoto(LiveRequest(videoURL: source, cover: .frame(seconds: requested), segment: range), outputDir: dir.appendingPathComponent("s-\(rotated)-\(index)"))
                XCTAssertEqual(pair.segment, range)
                XCTAssertTrue(pair.warnings.isEmpty)
                XCTAssertEqual(pair.stillTime.seconds, requested.map { max(0.5, $0) } ?? (59.0 / 30), accuracy: 0.0001)
                let asset = AVURLAsset(url: pair.videoURL)
                let duration = try await asset.load(.duration)
                XCTAssertEqual(duration.seconds, 2, accuracy: 1.0 / 30)
                XCTAssertEqual(pair.size, rotated ? CGSize(width: 240, height: 160) : CGSize(width: 160, height: 240))
                let gen = AVAssetImageGenerator(asset: asset)
                gen.requestedTimeToleranceBefore = .zero; gen.requestedTimeToleranceAfter = .zero
                let original = AVAssetImageGenerator(asset: AVURLAsset(url: source))
                original.appliesPreferredTrackTransform = true
                original.requestedTimeToleranceBefore = .zero; original.requestedTimeToleranceAfter = .zero
                func compare(_ decoded: CGImage, at t: Double) throws {
                    let expected = try original.copyCGImage(at: CMTime(seconds: 2 + t, preferredTimescale: 60000), actualTime: nil)
                    let a = pixels(decoded), b = pixels(expected)
                    XCTAssertEqual(a.count, b.count)
                    var delta = 0
                    for index in 0..<min(a.count, b.count) where index % 4 != 3 { delta += abs(Int(a[index]) - Int(b[index])) }
                    XCTAssertLessThan(Double(delta) / Double(a.count / 4 * 3), 8, "逐帧序号条码必须一致")
                }
                for t in [0.0, 59.0 / 30, pair.stillTime.seconds] {
                    try compare(gen.copyCGImage(at: CMTime(seconds: t, preferredTimescale: 60000), actualTime: nil), at: t)
                }
                try compare(image(pair.imageURL), at: pair.stillTime.seconds)
                try await checkPair(pair)
            }
        }
    }
    func testRejectInvalidSegmentsAndDefaultCompatibility() async throws {
        let dir = try directory(), source = try await video(in: dir, width: 160, height: 240, seconds: 7)
        for (index, values) in [(0.0, 0.8), (0.0, 3.5), (6.0, 2.0), (-1.0, 2.0)].enumerated() {
            do {
                _ = try await makeLivePhoto(LiveRequest(videoURL: source, segment: CMTimeRange(start: CMTime(seconds: values.0, preferredTimescale: 600), duration: CMTime(seconds: values.1, preferredTimescale: 600))), outputDir: dir.appendingPathComponent("bad\(index)"))
                XCTFail("应拒绝非法片段")
            } catch { XCTAssertTrue(error.localizedDescription.contains("片段")) }
        }
        let legacy = try await makeLivePhoto(LiveRequest(videoURL: source), outputDir: dir.appendingPathComponent("legacy"))
        let explicit = try await makeLivePhoto(LiveRequest(videoURL: source, segment: CMTimeRange(start: CMTime(value: 4, timescale: 1), duration: CMTime(value: 3, timescale: 1))), outputDir: dir.appendingPathComponent("explicit"))
        XCTAssertEqual(legacy.stillTime, explicit.stillTime)
        XCTAssertEqual(legacy.size, explicit.size)
        XCTAssertEqual(legacy.segment, explicit.segment)
        XCTAssertEqual(legacy.warnings.count, 1); XCTAssertTrue(explicit.warnings.isEmpty)
    }

}
