# 小喵 Player iOS 原地移植完整说明（含排错指南，供本人及 AI 接手维护）

本项目基于上游仓库 `azxcvn/xiaomiao-player`（`v1.4.0`，Flutter + `media_kit` / `libmpv`）原地移植到 iOS。
所有相对于上游原版的改动均已记录在同目录的 **`IOS_PORT_CHANGES.patch`** 中；如果后续编译或运行报错，把本文件和 `IOS_PORT_CHANGES.patch` 一起交给 AI，就能瞬间定位所有改动点。

---

## 一、改了哪些文件（完整清单）

### 1. 新增文件（7 个）
| 文件路径 | 作用 |
|---|---|
| `lib/services/network/mkv_cover_extractor.dart` | 纯 Dart 实现的 MKV/EBML HTTP Range 解析器：只读文件开头 64 KB 找 `SeekHead -> Attachments` 偏移，再拉取最多 3 MB 的 `AttachedFile` 提取内嵌封面图（不下整片）。 |
| `lib/services/network/network_cover_service.dart` | 网络视频封面提取与磁盘缓存服务（缓存路径 `<Caches>/webdav_covers/<sha1>.jpg`，最大并发 2）：MKV 走 `MkvCoverExtractor`，MP4/M4V/MOV 走 iOS 原生 `AVURLAsset`，并提供 `saveScreenshotCover()` 给无附件 MKV 播放截帧回填。 |
| `ios_overlay/Runner/AppDelegate.swift` | iOS 原生 Swift 桥接，注册原项目使用的 `MethodChannel("moumou/video_info")`，实现远程 MP4 内嵌封面提取（`AVURLAsset`）、亮度/音量/电量/网络状态、`AVAudioSession` 后台音频、文件选择器、缓存与崩溃日志；其余 Android 专属接口统一安全返回空/默认值，防止 `MissingPluginException`。 |
| `ios_overlay/Runner/Info.plist` | iOS 权限与网络配置：放行局域网和 HTTP 明文（`NSAllowsArbitraryLoads`、`NSAllowsLocalNetworking`、`NSLocalNetworkUsageDescription`，WebDAV 局域网 NAS 和 `127.0.0.1` 本地代理必需）、后台音频、横竖屏方向与文件共享。 |
| `ios_overlay/Podfile` | iOS CocoaPods 配置：最低系统版本 `iOS 14.0`、`use_frameworks!`、关闭 Bitcode，确保 `media_kit_libs_ios_video` 正常链接。 |
| `.github/workflows/build-ios-ipa.yml` | GitHub Actions（`macos-latest`）自动编译脚本：生成标准 `ios/` Xcode 工程 → 覆盖 `ios_overlay/` → `pod install` → `flutter build ios --release --no-codesign` → 打包 `xiaomiao-player-ios-unsigned.ipa`。 |
| `IOS_PORT_CHANGES.patch` | 相对上游 `v1.4.0` 的完整 `git diff` 补丁文件，方便核对每一行改动。 |

### 2. 原地修改的原项目文件（11 个）
| 文件路径 | 改了什么 / 为什么改 |
|---|---|
| `lib/main.dart` | iOS 端底栏改为 3 个入口：「WebDAV (`NetworkStoragePage`)」「历史记录 (`PlaybackHistoryPage`)」「我的 (`SettingsPage`)」；跳过仅面向 Android APK 的自动更新弹窗。 |
| `lib/utils/decode_policy.dart` | 在 `Platform.isIOS` 下把 Android 的 `mediacodec` 链映射为 iOS 的 VideoToolbox 链（`videotoolbox,videotoolbox-copy,no` / `videotoolbox-copy,no`）。 |
| `lib/services/player_renderer_settings.dart` | 跳过仅针对 Android `media_kit_video` 的 `gpu-context=auto` / `gpu-api=vulkan,opengl` 覆盖（iOS 走原生 OpenGL/Metal 纹理管线，写 Android 参数会导致黑屏）。 |
| `lib/pages/player/player_page.dart` | 1) iOS 下 `VideoControllerConfiguration.vo` 传 `null`、`hwdec` 用 VideoToolbox、`libassAndroidFontsDir` 传 `null`（iOS libass 原生走 CoreText，不需要 Android 的 `/system/fonts`）；2) 新增 `_stateKey`（网络视频用 `net://<connId>|<remotePath>`）统一接入历史记录与进度保存/恢复，并在切集 `_switchTo` 时先保存旧进度再切换 `_networkSource`；3) 新增 `_scheduleNetworkCoverCapture()`，对无内嵌附件的 MKV 在开播 2 秒后由 `libmpv` 截一帧写入封面缓存。 |
| `lib/models/playback_history_entry.dart` | 历史条目新增可选字段 `networkConnectionId`、`networkRemotePath` 和 `isNetwork`，向下兼容旧 JSON。 |
| `lib/services/playback_history_service.dart` | `record()` 支持持久化保存 `networkConnectionId` 和 `networkRemotePath`。 |
| `lib/utils/playback_history.dart` | 新增 `networkHistoryKey(connectionId, remotePath)`；`recordPlaybackHistory()` 允许带 `networkSource` 的 WebDAV 视频写入历史（原版因回环 URL 失效直接跳过了）。 |
| `lib/pages/settings/playback_history_page.dart` | 点击网络历史条目时，根据 `networkConnectionId` 查 WebDAV 配置、重新向 `NetworkRepository` 申请回环代理 URL 并传入 `networkSource` 启动播放页（支持自动续播与同目录切集）；列表卡片透传 `connectionId`/`remotePath` 以显示封面与进度条。 |
| `lib/widgets/video_card.dart` | 网络视频卡片接入 `NetworkCoverService` 异步拉取并监听内嵌封面更新；读取播放进度时改用 `networkHistoryKey(...)`。 |
| `lib/pages/network/network_browser_page.dart` | WebDAV 目录页的视频卡片开启 `VideoField.progress`，直接展示观看进度条与百分比。 |
| `lib/services/device_services.dart` | 新增 `extractRemoteCover(url, outputPath)` 平台通道调用，供 MP4 调起 Swift 侧 `AVURLAsset`。 |

---

## 二、怎么编出 `.ipa`（GitHub Actions 云端编译）

1. 解压本压缩包，将 `xiaomiao-player-ios/` 里的全部内容（包含隐藏目录 `.github/`）推到你自己的 GitHub 仓库（公开或私有都行）。
2. 在 GitHub 仓库顶部点 **Actions** → 左侧选 **Build iOS IPA (Unsigned)** → 点右上角 **Run workflow**。
3. 等约 5–10 分钟跑完，在底部 **Artifacts** 下载 `xiaomiao-player-ios-unsigned-ipa`，解压得到 `xiaomiao-player-ios-unsigned.ipa`。
4. 越狱设备可直接用 TrollStore / Filza 安装；未越狱设备可用 AltStore / SideStore / Sideloadly 自签安装。

---

## 三、常见问题与排错速查（给自己或 AI 看）

1. **GitHub Actions 报 Dart SDK 版本不满足（`pubspec.yaml` 写着 `sdk: ^3.12.2`）**
   - 原因：如果 runner 的 `channel: stable` 还没升到 Dart 3.12+，会卡在 `flutter pub get`。
   - 解决：把 `.github/workflows/build-ios-ipa.yml` 里的 `channel: stable` 改成 `channel: beta` 或指定具体 `flutter-version`。
2. **Xcode / CocoaPods 编译 `media_kit_libs_ios_video` 报错**
   - 检查 `ios_overlay/Podfile` 里的 `platform :ios, '14.0'` 和 `IPHONEOS_DEPLOYMENT_TARGET`，不要低于 13.0；如果报 `DT_TOOLCHAIN_DIR` 或 Sandbox 权限错，在 `post_install` 里同步修复。
3. **WebDAV 连不上局域网 NAS 或播放转圈**
   - 先确认 iOS 系统「设置 → 小喵Player → 本地网络」权限已打开（对应 `ios_overlay/Runner/Info.plist` 的 `NSLocalNetworkUsageDescription`）。
   - 确认 `Info.plist` 里的 `NSAllowsArbitraryLoads` 和 `NSAllowsLocalNetworking` 均为 `true`（否则 `http://127.0.0.1` 代理和 HTTP WebDAV 会被 ATS 拦截）。
4. **MKV / MP4 有声音没画面（黑屏）或卡顿**
   - 查 `lib/pages/player/player_page.dart` 的 `VideoControllerConfiguration`（确保 iOS 上 `vo: null`）以及 `lib/utils/decode_policy.dart`（确保 iOS 上走 `videotoolbox` 而不是 `mediacodec`）；若个别 10bit/特殊封装 MKV 硬解异常，可在 App 内「设置 → 解码」切到「软解 (`no`)」测试。
5. **部分 MKV 列表一开始没封面**
   - 正常现象：若该 BT 压制组的 MKV 封装里本身没有 `Attachments` 封面附件，`MkvCoverExtractor` 返回空；点进去播满 2 秒后，`player_page.dart` 的 `_scheduleNetworkCoverCapture()` 会自动截一帧写进缓存，退回列表和历史页就会显示。
6. **历史记录点开提示服务器已删除**
   - 历史记录按 `networkConnectionId` 关联 WebDAV 账号，删掉并重建服务器会导致 ID 变化，重新播一次即可更新。
