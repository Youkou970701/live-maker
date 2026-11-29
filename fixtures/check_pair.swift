// 实况照片配对检查（Claude 验收用，Mac 上跑，不改文件）
// 用法：swift fixtures/check_pair.swift <封面.jpg|.heic> <视频.mov> [期望关键帧秒数]
// 检查：封面 MakerApple[17] 与视频 content.identifier 一致；视频有 still-image-time 定时元数据轨，
//      时间落在期望关键帧附近（±1 帧）；报告尺寸、比例、时长、帧率、编码、有无音轨。
import AVFoundation
import Foundation
import ImageIO

var failures: [String] = []
func ok(_ s: String) { print("✓ " + s) }
func bad(_ s: String) { print("✗ " + s); failures.append(s) }

let args = CommandLine.arguments
guard args.count >= 3 else {
    print("用法：swift check_pair.swift <封面> <视频.mov> [期望关键帧秒数]"); exit(2)
}
let imageURL = URL(fileURLWithPath: args[1])
let videoURL = URL(fileURLWithPath: args[2])
let expectedStill: Double? = args.count > 3 ? Double(args[3]) : nil

// ---------- 封面 ----------
var imageID: String?
var imageSize = CGSize.zero
if let src = CGImageSourceCreateWithURL(imageURL as CFURL, nil),
   let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] {
    let w = props[kCGImagePropertyPixelWidth as String] as? Int ?? 0
    let h = props[kCGImagePropertyPixelHeight as String] as? Int ?? 0
    imageSize = CGSize(width: w, height: h)
    print("封面 \(imageURL.lastPathComponent)：\(w)×\(h)，类型 \(CGImageSourceGetType(src) as String? ?? "?")")
    if let maker = props[kCGImagePropertyMakerAppleDictionary as String] as? [String: Any],
       let id = maker["17"] as? String {
        imageID = id; ok("封面 MakerApple[17] = \(id)")
    } else { bad("封面没有 MakerApple[17]（content identifier）") }
} else { bad("封面读不出来") }

// ---------- 视频 ----------
let asset = AVURLAsset(url: videoURL)
let sem = DispatchSemaphore(value: 0)
Task {
    defer { sem.signal() }
    do {
        let duration = try await asset.load(.duration).seconds
        let meta = try await asset.load(.metadata)
        var videoID: String?
        for item in meta where (item.key as? String) == "com.apple.quicktime.content.identifier" {
            videoID = try await item.load(.stringValue)
        }
        if let v = videoID { ok("视频 content.identifier = \(v)") } else { bad("视频没有 com.apple.quicktime.content.identifier") }
        if let a = imageID, let b = videoID { a == b ? ok("两边 identifier 一致") : bad("两边 identifier 不一致") }

        let vtracks = try await asset.loadTracks(withMediaType: .video)
        var frameDur = 1.0 / 30
        if let v = vtracks.first {
            let size = try await v.load(.naturalSize)
            let t = try await v.load(.preferredTransform)
            let shown = size.applying(t)
            let fps = try await v.load(.nominalFrameRate)
            if fps > 0 { frameDur = 1.0 / Double(fps) }
            let fmts = try await v.load(.formatDescriptions)
            let codec = fmts.first.map { CMFormatDescriptionGetMediaSubType($0) }.map { c -> String in
                let b = [UInt8((c >> 24) & 255), UInt8((c >> 16) & 255), UInt8((c >> 8) & 255), UInt8(c & 255)]
                return String(bytes: b, encoding: .ascii) ?? "?"
            } ?? "?"
            let w = abs(Int(shown.width)), h = abs(Int(shown.height))
            print(String(format: "视频：%d×%d，%.3f 秒，%.2f fps，编码 %@", w, h, duration, fps, codec))
            if imageSize.width > 0 {
                let r1 = imageSize.width / imageSize.height, r2 = Double(w) / Double(h)
                abs(r1 - r2) < 0.01 ? ok(String(format: "封面与视频比例一致（%.4f）", r1))
                                    : bad(String(format: "封面比例 %.4f ≠ 视频 %.4f", r1, r2))
            }
        } else { bad("没有视频轨") }
        let atracks = try await asset.loadTracks(withMediaType: .audio)
        print("音轨：\(atracks.count) 条")

        // still-image-time 定时元数据轨
        let mtracks = try await asset.loadTracks(withMediaType: .metadata)
        var stillTime: Double?
        for t in mtracks {
            let fmts = try await t.load(.formatDescriptions)
            let ids = fmts.flatMap { (CMMetadataFormatDescriptionGetIdentifiers($0) as? [String]) ?? [] }
            guard ids.contains(where: { $0.hasSuffix("com.apple.quicktime.still-image-time") }) else { continue }
            let reader = try AVAssetReader(asset: asset)
            let out = AVAssetReaderTrackOutput(track: t, outputSettings: nil)
            reader.add(out)
            let adaptor = AVAssetReaderOutputMetadataAdaptor(assetReaderTrackOutput: out)
            reader.startReading()
            while let g = adaptor.nextTimedMetadataGroup() {
                if g.items.contains(where: { ($0.identifier?.rawValue ?? "").hasSuffix("still-image-time") }) {
                    stillTime = g.timeRange.start.seconds; break
                }
            }
        }
        if let s = stillTime {
            ok(String(format: "still-image-time 在 %.3f 秒", s))
            if s < 0 || s > duration { bad("still-image-time 不在视频时长内") }
            if let e = expectedStill {
                abs(s - e) <= frameDur + 1e-3 ? ok(String(format: "与期望关键帧 %.3f 秒相差 ≤1 帧", e))
                                             : bad(String(format: "与期望关键帧 %.3f 秒相差超过 1 帧", e))
            }
        } else { bad("没有 still-image-time 定时元数据轨") }

        // ---------- 墙纸布局（11/28 真机结论，见 docs/requirements.md 第 2 节） ----------
        let videoTrack = vtracks.first
        var infoCount = 0, stillKeysOK = false
        for t in mtracks {
            let fmts = try await t.load(.formatDescriptions)
            let ids = fmts.flatMap { (CMMetadataFormatDescriptionGetIdentifiers($0) as? [String]) ?? [] }
            let isInfo = ids.contains { $0.hasSuffix("live-photo-info") }
            let isStill = ids.contains { $0.hasSuffix("still-image-time") }
            if let v = videoTrack {
                let assoc = try await t.loadAssociatedTracks(ofType: .metadataReferent)
                let tid = v.trackID
                assoc.contains { $0.trackID == tid } ? ok("\(isInfo ? "info" : isStill ? "still" : "metadata") 轨 cdsc 指向视频轨")
                                                    : bad("\(isInfo ? "info" : isStill ? "still" : "metadata") 轨没有 cdsc 关联视频轨")
            }
            let reader = try AVAssetReader(asset: asset)
            let out = AVAssetReaderTrackOutput(track: t, outputSettings: nil); reader.add(out); reader.startReading()
            var n = 0
            while let s = out.copyNextSampleBuffer() {
                n += CMSampleBufferGetNumSamples(s)
                if isStill, let blk = CMSampleBufferGetDataBuffer(s) {
                    var len = 0; var ptr: UnsafeMutablePointer<CChar>?
                    CMBlockBufferGetDataPointer(blk, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &len, dataPointerOut: &ptr)
                    let d = Data(bytes: ptr!, count: len)
                    // 期望：[size][key 1][0xFF] + [size][key 2][9×Float64 大端单位矩阵]
                    var ident = Data(); for v: Double in [1,0,0,0,1,0,0,0,1] { withUnsafeBytes(of: v.bitPattern.bigEndian) { ident.append(contentsOf: $0) } }
                    stillKeysOK = d.count == 9 + 8 + 72 && d[8] == 0xFF && d.suffix(72) == ident
                }
            }
            if isInfo { infoCount = n }
            if isStill { n == 1 ? ok("still 轨 1 个样本") : bad("still 轨有 \(n) 个样本（应为 1）") }
        }
        stillKeysOK ? ok("still 样本 = still-image-time -1 + 单位矩阵 transform") : bad("still 样本不是 -1 + 单位矩阵两 key")
        if let v = videoTrack {
            let r = try AVAssetReader(asset: asset); let o = AVAssetReaderTrackOutput(track: v, outputSettings: nil); r.add(o); r.startReading()
            var frames = 0, lastDTS = -1.0, reordered = false, sinceKey = 0, maxGap = 0
            while let s = o.copyNextSampleBuffer() {
                let n = CMSampleBufferGetNumSamples(s); if n == 0 { continue }
                frames += n
                let pts = CMSampleBufferGetPresentationTimeStamp(s).seconds
                let dts = CMSampleBufferGetDecodeTimeStamp(s)
                if dts.isValid && abs(dts.seconds - pts) > 1e-6 { reordered = true }
                if pts < lastDTS { reordered = true }; lastDTS = pts
                let att = CMSampleBufferGetSampleAttachmentsArray(s, createIfNecessary: false) as? [[CFString: Any]]
                let notSync = (att?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
                if notSync { sinceKey += 1; maxGap = max(maxGap, sinceKey) } else { sinceKey = 0 }
            }
            infoCount == frames ? ok("info 样本数 = 视频帧数（\(frames)）") : bad("info 样本 \(infoCount) ≠ 视频帧 \(frames)")
            !reordered ? ok("无 B 帧（解码顺序 = 显示顺序）") : bad("有帧重排（B 帧）")
            maxGap < 30 ? ok("关键帧间隔 ≤ 30 帧（最长 \(maxGap + 1)）") : bad("关键帧间隔 \(maxGap + 1) 帧 > 30")
            if let f = try await v.load(.formatDescriptions).first {
                let ext = CMFormatDescriptionGetExtensions(f) as? [String: Any] ?? [:]
                let prim = ext[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String
                let tf = ext[kCMFormatDescriptionExtension_TransferFunction as String] as? String
                let mx = ext[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String
                let r709 = kCMFormatDescriptionColorPrimaries_ITU_R_709_2 as String
                (prim == r709 && tf == (kCMFormatDescriptionTransferFunction_ITU_R_709_2 as String) && mx == (kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2 as String))
                    ? ok("Rec.709") : print("⚠ 颜色标签不全是 Rec.709（实况3 真机可用的样片也只标了矩阵，仅提示）（\(prim ?? "-") / \(tf ?? "-") / \(mx ?? "-")）")
                let depth = ext["BitsPerComponent"] as? Int ?? (ext[kCMFormatDescriptionExtension_Depth as String] as? Int).map { $0 == 24 ? 8 : $0 }
                if let d = depth, d > 8 && d != 24 { bad("位深 \(d)") }
            }
            let shown = try await v.load(.naturalSize).applying(try await v.load(.preferredTransform))
            max(abs(shown.width), abs(shown.height)) <= 1920 ? ok("长边 ≤ 1920") : bad("长边超过 1920")
            (duration >= 1 - 1e-3 && duration <= 3 + 1e-3) ? ok("时长在 1–3 秒") : bad(String(format: "时长 %.3f 秒不在 1–3 秒", duration))
            if let s = stillTime, s < 0.5 - 1e-3 { bad("still-image-time 早于 0.5 秒") }
        }
    } catch { bad("视频读不出来：\(error)") }
}
sem.wait()
print(failures.isEmpty ? "\n结论：PASS" : "\n结论：FAIL（\(failures.count) 项）")
exit(failures.isEmpty ? 0 : 1)
