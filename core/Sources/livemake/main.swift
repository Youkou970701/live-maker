import Foundation
import LiveCore
import CoreMedia

@main struct CLI {
    static func main() async {
        do {
            var args = Array(CommandLine.arguments.dropFirst())
            guard !args.isEmpty else { throw LiveError.message("用法：livemake <视频> [--start 秒 --duration 秒] [--frame 秒 | --cover 图片] [--max-long-side 2340] [--format heic|jpeg] -o <目录>") }
            let video = URL(fileURLWithPath: args.removeFirst())
            var request = LiveRequest(videoURL: video), output: URL?, hasCover = false
            var start: Double?, duration: Double?
            while !args.isEmpty {
                let key = args.removeFirst()
                guard !args.isEmpty else { throw LiveError.message("参数缺少值：\(key)") }
                let value = args.removeFirst()
                switch key {
                case "--start": guard start == nil, let n = Double(value), n.isFinite, n >= 0 else { throw LiveError.message("片段起点无效或重复") }; start = n
                case "--duration": guard duration == nil, let n = Double(value), n.isFinite, n > 0 else { throw LiveError.message("片段时长无效或重复") }; duration = n
                case "--frame": guard !hasCover, let n = Double(value), n.isFinite, n >= 0 else { throw LiveError.message("封面参数无效或重复") }; request.cover = .frame(seconds: n); hasCover = true
                case "--cover": guard !hasCover else { throw LiveError.message("封面参数重复") }; request.cover = .image(URL(fileURLWithPath: value)); hasCover = true
                case "--max-long-side": guard let n = Int(value), n >= 2 else { throw LiveError.message("尺寸无效") }; request.maxLongSide = n
                case "--format": guard ["heic", "jpeg"].contains(value) else { throw LiveError.message("格式应为 heic 或 jpeg") }; request.coverFormat = value == "heic" ? .heic : .jpeg
                case "-o": output = URL(fileURLWithPath: value)
                default: throw LiveError.message("未知参数：\(key)")
                }
            }
            guard (start == nil) == (duration == nil) else { throw LiveError.message("--start 和 --duration 必须一起提供") }
            if let start, let duration { request.segment = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 60000), duration: CMTime(seconds: duration, preferredTimescale: 60000)) }
            guard let output else { throw LiveError.message("必须指定 -o 输出目录") }
            let pair = try await makeLivePhoto(request, outputDir: output)
            let json: [String: Any] = ["segmentStart": pair.segment.start.seconds, "segmentDuration": pair.segment.duration.seconds, "identifier": pair.identifier, "stillTime": pair.stillTime.seconds, "width": Int(pair.size.width), "height": Int(pair.size.height), "coverWasCropped": pair.coverWasCropped, "warnings": pair.warnings]
            print(String(data: try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]), encoding: .utf8)!)
        } catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); exit(1) }
    }
}
