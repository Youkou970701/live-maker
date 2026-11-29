// Metadata layout adapted from LivePaper (MIT, Yuyang Zeng).
// Reference: open-wallpaper-engine-mac PR #288; see README and LICENSE.
import Foundation
import AVFoundation
extension Data {
  init(hex: String) { var b=[UInt8](); var i=hex.startIndex; while i<hex.endIndex { let n=hex.index(i,offsetBy:2); b.append(UInt8(hex[i..<n],radix:16)!); i=n }; self.init(b) }
  mutating func be<T: FixedWidthInteger>(_ v: T) { Swift.withUnsafeBytes(of: v.bigEndian) { append(contentsOf: $0) } }
}
func atom(_ cc: String, _ p: Data) -> Data { var d=Data(); d.be(UInt32(8+p.count)); d.append(Data(cc.utf8)); d.append(p); return d }
func atomK(_ k: UInt32, _ p: Data) -> Data { var d=Data(); d.be(UInt32(8+p.count)); d.be(k); d.append(p); return d }
func keyd(_ k: String) -> Data { atom("keyd", Data("mdta".utf8)+Data(k.utf8)) }
func wk(_ t: UInt32) -> Data { var d=Data(); d.be(UInt32(0)); d.be(t); return d }
func rdns(_ s: String) -> Data { var d=Data(); d.be(UInt32(1)); d.append(Data(s.utf8)); return d }
func fmt(_ keys: Data) -> CMFormatDescription {
  var body=Data(count:6); body.be(UInt16(1)); body.append(atom("keys", keys))
  let data=atom("mebx", body); var desc: CMFormatDescription?
  let st=data.withUnsafeBytes { CMMetadataFormatDescriptionCreateFromBigEndianMetadataDescriptionData(allocator: kCFAllocatorDefault, bigEndianMetadataDescriptionData: $0.bindMemory(to: UInt8.self).baseAddress!, size: data.count, flavor: nil, formatDescriptionOut: &desc) }
  precondition(st==noErr, "fmt \(st)"); return desc!
}
func sample(_ bytes: Data, _ f: CMFormatDescription, _ t: CMTime, _ dur: CMTime) -> CMSampleBuffer {
  var blk: CMBlockBuffer?
  CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes.count, blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: bytes.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &blk)
  _ = bytes.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: blk!, offsetIntoDestination: 0, dataLength: bytes.count) }
  var timing=CMSampleTimingInfo(duration: dur, presentationTimeStamp: t, decodeTimeStamp: .invalid); var size=bytes.count; var s: CMSampleBuffer?
  CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: blk, formatDescription: f, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &s)
  return s!
}

let plist=Data(hex:"62706c6973743030d301020304050c5f10214c69766550686f746f4d6574616461746153657475704461746156657273696f6e5d53797374656d56657273696f6e5f10114672616d65776f726b56657273696f6e731001d3060708090a0b5f101350726f647563744275696c6456657273696f6e5b50726f647563744e616d655e50726f6475637456657273696f6e583231413532373768596950686f6e65204f535431372e30d40d0e0f10111213145a436f72654d6f74696f6e5d434d43617074757265436f72655e483130495350536572766963657359436f72654d6564696158323836382e302e32573434362e352e335432302e325e333034352e36392e322e31312e340008000f0033004100550057005e00740080008f009800a200a700b000bb00c900d800e200eb00f300f80000000000000201000000000000001500000000000000000000000000000107"), info=Data(hex:"03000000bdc36d3ce3b5eb6d800000007b80ad425a2d64410a08cb3e7feea6bd79e9f63f000080400400ff00000000000000000000000000000000000000000007000000525e873ee66e52bf1b2a6ac4d37862bf761ed23dde3f8ec313f52f39b2f04439ff309dbf1a17f1ed1b070000206796ed1b07000000000000000000000000000000000000")

struct LivePhotoMetadataLayout {
    let infoInput: AVAssetWriterInput
    let stillInput: AVAssetWriterInput
    let infoFormat: CMFormatDescription
    let stillFormat: CMFormatDescription
    init(writer: AVAssetWriter, video: AVAssetWriterInput) throws {
        var dims = Data(); dims.be(UInt32(1920)); dims.be(UInt32(1440))
        infoFormat = fmt(atomK(1, keyd("com.apple.quicktime.live-photo-info")+atom("dtyp", rdns("com.apple.quicktime.com.apple.quicktime.live-photo-info"))+atom("setu", atom("cfgv",plist)+atom("dims",dims))+atom("ctps", atom("dtyp", wk(0)))))
        stillFormat = fmt(atomK(1, keyd("com.apple.quicktime.still-image-time")+atom("dtyp",wk(0x41))) + atomK(2, keyd("com.apple.quicktime.live-photo-still-image-transform")+atom("dtyp",wk(0x53))))
        infoInput = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: infoFormat)
        stillInput = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: stillFormat)
        for input in [infoInput, stillInput] {
            writer.add(input)
            let type = AVAssetTrack.AssociationType.metadataReferent.rawValue
            guard input.canAddTrackAssociation(withTrackOf: video, type: type) else { throw LiveError.message("无法关联元数据轨") }
            input.addTrackAssociation(withTrackOf: video, type: type)
        }
    }
    func appendStill(at time: CMTime) throws {
        var matrix = Data(); for v: Double in [1,0,0,0,1,0,0,0,1] { matrix.be(v.bitPattern) }
        guard stillInput.append(sample(atomK(1, Data([255])) + atomK(2, matrix), stillFormat, CMTimeConvertScale(time, timescale: 600, method: .roundHalfAwayFromZero), CMTime(value: 1, timescale: 600))) else { throw LiveError.message("实况封面元数据写入失败") }
        stillInput.markAsFinished()
    }
    func appendInfo(at time: CMTime, duration: CMTime) throws {
        guard infoInput.append(sample(atomK(1, info), infoFormat, CMTimeConvertScale(time, timescale: 600, method: .roundHalfAwayFromZero), duration)) else { throw LiveError.message("逐帧相机元数据写入失败") }
    }
}

// MIT License
//
// Copyright (c) 2026 Yuyang Zeng
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.
