// 用法: swift livewall.swift 输入.mov(HEVC 8bit, ≤1920) 输出.mov 内容ID 封面帧序号
// 布局参照 LivePaper (MIT, Yuyang Zeng) / open-wallpaper-engine-mac PR#288 的实测：
// still-image-time=-1 + still-image-transform(单位矩阵) 一个样本；live-photo-info 每帧一个；两条轨都 cdsc 指向视频轨。
import AVFoundation
import CoreMedia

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

let a=CommandLine.arguments
let inURL=URL(fileURLWithPath:a[1]), outURL=URL(fileURLWithPath:a[2]); let cid=a[3]; let keyFrame=Int(a[4])!
let plist=Data(hex:"62706c6973743030d301020304050c5f10214c69766550686f746f4d6574616461746153657475704461746156657273696f6e5d53797374656d56657273696f6e5f10114672616d65776f726b56657273696f6e731001d3060708090a0b5f101350726f647563744275696c6456657273696f6e5b50726f647563744e616d655e50726f6475637456657273696f6e583231413532373768596950686f6e65204f535431372e30d40d0e0f10111213145a436f72654d6f74696f6e5d434d43617074757265436f72655e483130495350536572766963657359436f72654d6564696158323836382e302e32573434362e352e335432302e325e333034352e36392e322e31312e340008000f0033004100550057005e00740080008f009800a200a700b000bb00c900d800e200eb00f300f80000000000000201000000000000001500000000000000000000000000000107"), info=Data(hex:"03000000bdc36d3ce3b5eb6d800000007b80ad425a2d64410a08cb3e7feea6bd79e9f63f000080400400ff00000000000000000000000000000000000000000007000000525e873ee66e52bf1b2a6ac4d37862bf761ed23dde3f8ec313f52f39b2f04439ff309dbf1a17f1ed1b070000206796ed1b07000000000000000000000000000000000000")
let asset=AVURLAsset(url:inURL); let vt=asset.tracks(withMediaType:.video)[0]
let fps=Int(vt.nominalFrameRate.rounded())
let reader=try! AVAssetReader(asset:asset); let rout=AVAssetReaderTrackOutput(track:vt, outputSettings:nil); reader.add(rout)
try? FileManager.default.removeItem(at:outURL)
let w=try! AVAssetWriter(outputURL:outURL, fileType:.mov)
let idItem=AVMutableMetadataItem(); idItem.key="com.apple.quicktime.content.identifier" as NSString; idItem.keySpace = .quickTimeMetadata; idItem.value=cid as NSString; idItem.dataType="com.apple.metadata.datatype.UTF-8"
w.metadata=[idItem]
let vin=AVAssetWriterInput(mediaType:.video, outputSettings:nil, sourceFormatHint:(vt.formatDescriptions.first as! CMFormatDescription))
vin.expectsMediaDataInRealTime=false; vin.transform=vt.preferredTransform; w.add(vin)

var dims=Data(); dims.be(UInt32(1920)); dims.be(UInt32(1440))
let infoF=fmt(atomK(1, keyd("com.apple.quicktime.live-photo-info")+atom("dtyp", rdns("com.apple.quicktime.com.apple.quicktime.live-photo-info"))+atom("setu", atom("cfgv",plist)+atom("dims",dims))+atom("ctps", atom("dtyp", wk(0)))))
let stillF=fmt(atomK(1, keyd("com.apple.quicktime.still-image-time")+atom("dtyp",wk(0x41))) + atomK(2, keyd("com.apple.quicktime.live-photo-still-image-transform")+atom("dtyp",wk(0x53))))
let infoIn=AVAssetWriterInput(mediaType:.metadata, outputSettings:nil, sourceFormatHint:infoF)
let stillIn=AVAssetWriterInput(mediaType:.metadata, outputSettings:nil, sourceFormatHint:stillF)
let ref=AVAssetTrack.AssociationType.metadataReferent.rawValue
for i in [infoIn, stillIn] { i.expectsMediaDataInRealTime=false; w.add(i); if i.canAddTrackAssociation(withTrackOf:vin, type:ref) { i.addTrackAssociation(withTrackOf:vin, type:ref) } else { print("no assoc") } }

func t600(_ i: Int) -> CMTime { CMTimeConvertScale(CMTime(value:CMTimeValue(i), timescale:CMTimeScale(fps)), timescale:600, method:.roundHalfAwayFromZero) }
w.startWriting(); reader.startReading(); w.startSession(atSourceTime:.zero)
var ident=Data(); for v in [1.0,0,0,0,1,0,0,0,1] { ident.be(v.bitPattern) }
let sp=atomK(1, Data([UInt8(bitPattern:-1)])) + atomK(2, ident)
precondition(stillIn.append(sample(sp, stillF, t600(keyFrame), CMTime(value:1,timescale:600))))
stillIn.markAsFinished()
var idx=0
while let s=rout.copyNextSampleBuffer() {
  if CMSampleBufferGetNumSamples(s)==0 { continue }
  while !vin.isReadyForMoreMediaData { usleep(1000) }
  precondition(vin.append(s))
  while !infoIn.isReadyForMoreMediaData { usleep(1000) }
  precondition(infoIn.append(sample(atomK(1,info), infoF, t600(idx), t600(1))))
  idx+=1
}
vin.markAsFinished(); infoIn.markAsFinished()
let sem=DispatchSemaphore(value:0); w.finishWriting{ sem.signal() }; sem.wait()
print("frames", idx, "fps", fps, "status", w.status.rawValue, w.error.map{"\($0)"} ?? "ok")
