# 视频转live工具

把相册视频转成 Live Photo，预览后保存，用于尝试动态锁屏壁纸。纯本地处理，无水印、网络请求、统计或第三方依赖。iOS 26+，Mac 命令行要求 macOS 14+。

实况照片由一张 HEIC（可选 JPEG）和一段 HEVC MOV 组成。图片 Apple MakerNote 的第 17 项与视频 content identifier 使用同一 UUID，视频另带 still-image-time 定时元数据轨。转换会去掉音轨、摆正方向、保留比例，帧率最高 30 fps，长边不超过 1920，视频片段长度 1–3 秒（App 里用胶片条选框自选，默认最后 3 秒），封面时间不早于片段开头 0.5 秒。封面可取片段里的一帧（默认最后一帧）或从照片居中裁切。设计和实测结论见 [docs/design.md](docs/design.md)。

## Mac 命令行

安装 Xcode 并选择其命令行工具后运行：

```sh
swift test --package-path core
swift run --package-path core livemake input.mp4 -o output/default
swift run --package-path core livemake input.mp4 --frame 1.5 -o output/frame
swift run --package-path core livemake input.mp4 --start 2 --duration 2 -o output/segment
swift run --package-path core livemake input.mp4 --cover cover.png --format jpeg -o output/custom
```

`--start`/`--duration` 指定原视频里的片段（必须一起给），`--frame` 相对片段起点；不给片段时取最后最多 3 秒。输出同名图片、MOV 和一行 JSON（identifier、stillTime 秒、width、height、coverWasCropped、segmentStart、segmentDuration、warnings）。请每次使用新目录，已有同名文件不会覆盖。

## iPhone 使用和免费签名

1. 用 Xcode 26 或更新版本打开 `ios/LiveMaker.xcodeproj`，安装对应 iOS SDK。
2. 将 `ios/Config/Local.example.xcconfig` 复制为 `ios/Config/Local.xcconfig`，填写自己的开发团队和唯一包名前缀。此文件已忽略，勿提交签名资料。
3. Xcode → Settings → Accounts 添加自己的 Apple ID，选 Personal Team。连接 iPhone，开启开发者模式，选择手机作为运行目标，点 Run；首次可能需要在手机设置中信任开发者。
4. 免费个人签名通常 7 天后过期，重新运行安装即可；已保存的照片不受影响。Apple 对免费签名数量有约束，以 Xcode 提示为准。
5. App 中选视频 → 选封面 → 生成并预览 → 存到相册。读取用系统选择器，只申请添加照片权限。

不配置 Local.xcconfig 也可以在 Apple Silicon Mac 编译模拟器（Intel Mac 请按本机架构改为 x86_64，或在 Xcode 选择具体模拟器）：

```sh
xcodebuild build -project ios/LiveMaker.xcodeproj -scheme LiveMaker -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO ARCHS=arm64
```

## 验证范围

Mac 侧可验证文件配对、编码和元数据（`swift fixtures/check_pair.swift <封面> <mov> [封面秒数]`）；模拟器可验证界面和生成。相册能播放不代表一定能做动态锁屏：实测锁屏只播放镜头运动和局部光效，画面内容从无到有、整体明暗变化的视频亮屏不会动（见 docs/design.md）。

采用 MIT 许可。示例视频和个人签名配置不随仓库分发。

## 元数据来源

墙纸元数据布局与常量改编自 [LivePaper](https://github.com/Yuyang16Z/LivePaper)（MIT，Yuyang Zeng），经 [open-wallpaper-engine-mac PR #288](https://github.com/deepratna-awale/open-wallpaper-engine-mac/pull/288) 的参考布局移植到重新编码流程（`fixtures/reference/livewall.swift` 是验证用的直通写入脚本）。原许可声明保留在 `LivePhotoMetadataLayout.swift`。此布局在目标系统上的墙纸效果仍需真机验证。
