# ClipForge MVP

这是 ClipForge 的 Swift 原生工程骨架。当前版本已经接入 ScreenCaptureKit 的鼠标所在显示器、区域和活动窗口截图链路，并提供全局热键、贴纸、保存、剪贴板和 OCR 菜单动作。

## 目录

- `Sources/ClipForgeCore/Models.swift` 定义截图模式、资产和会话状态。
- `Sources/ClipForgeCore/AssetStore.swift` 在 Application Support 下持久化资产索引，并托管截图文件副本。
- `Sources/ClipForgeCore/CaptureCoordinator.swift` 管理单次截图会话和取消后的状态恢复。
- `Sources/ClipForgeCore/LongCaptureEngine.swift` 预留 Swift 基线和 Rust 后端协议。
- `Sources/ClipForgeApp/main.swift` 提供菜单栏应用入口。
- `Sources/ClipForgeApp/ScreenCaptureProvider.swift` 负责屏幕录制权限、排除 ClipForge 自身窗口的显示器采集和 PNG 写入。
- `Sources/ClipForgeApp/SelectionOverlay.swift` 提供冻结帧上的区域选区覆盖层。
- `Sources/ClipForgeApp/PinWindowManager.swift` 创建可移动、可缩放、可置顶的贴纸窗口。
- `Sources/ClipForgeApp/OCRService.swift` 封装 Vision 中文和英文 OCR。
- `Sources/ClipForgeApp/OCRResultPanel.swift` 展示原文、复制按钮和当前 SDK 中 macOS 26+ 的系统翻译入口。
- `Sources/ClipForgeApp/ResultActions.swift` 负责图片复制、保存和 OCR 文字复制。
- `Sources/ClipForgeApp/GlobalHotKeyManager.swift` 注册 Cmd + Shift + 2/3/4 全局快捷键。
- `Sources/ClipForgeApp/HotKeySettingsController.swift` 提供快捷键选择、冲突校验和持久化。
- `Sources/ClipForgeCore/PixelCoordinateMapper.swift` 处理 Retina 选区到像素坐标的转换。
- `Sources/ClipForgeApp/WindowSelectionOverlay.swift` 提供窗口高亮和点击选择。
- `Sources/ClipForgeApp/ManualLongCaptureController.swift` 提供固定选区、用户滚动、逐帧采集和长图生成的 Beta 流程。
- `Sources/ClipForgeApp/ImageOverlapDetector.swift` 根据相邻帧亮度采样估算重叠高度，检测失败时回退到安全比例。
- `Sources/ClipForgeApp/CaptureResultToolbar.swift` 在每次截图完成后提供复制、保存、贴纸和 OCR 操作。
- `Tests/ClipForgeCoreTests` 验证纯 Swift 核心契约。

## 验证

```bash
swift build
swift test
```

项目要求 macOS 14 或更高版本，以及 Swift 6 工具链。CI 使用 GitHub Actions 的 `macos-14` runner 执行同样的 `swift build` 和 `swift test` 命令。

首次开发时可以直接运行 `swift build`。本地测试会使用隔离的临时 AssetStore 目录，不会污染用户的 Application Support 数据。

## 打包和权限

使用 `./build-app.sh` 生成并签名 `ClipForge.app`。脚本默认使用 ad-hoc 签名。需要签名身份时通过 `CODESIGN_IDENTITY` 传入，需要不同构建目录时通过 `BUILD_PATH` 传入。仓库不包含 Developer ID、证书或公证凭据。

应用是菜单栏应用，首次启动时会显示屏幕录制权限引导。引导会先说明权限用途，再由你点击“打开系统设置”触发系统请求并打开权限页面。这个权限用于读取屏幕内容并生成截图，截图保存在本机。

在系统设置中，请打开“隐私与安全性”里的“屏幕录制”或名称相近的项目。如果列表中没有 ClipForge，请点击“+”并选择当前的 `ClipForge.app`。完成后回到引导窗口，点击“重新检查权限”。窗口获得焦点或应用从后台回到前台时也会自动刷新状态。部分 macOS 版本在刚授权后需要重新启动应用。

以后可以从菜单栏的“屏幕录制权限设置…”再次打开引导。ClipForge 只申请屏幕录制权限，不申请辅助功能、输入监控、摄像头或麦克风权限。自动滚动长截图尚未实现，因此暂时不申请辅助功能权限。

## 当前边界

- 长截图固定区域和手动滚动流程已经可用，最多 30 帧、输出高度最多 200000 像素。
- 重叠高度使用相邻帧亮度采样估算，低质量内容会回退到保守重叠比例。
- 系统翻译入口按当前 SDK 的 TranslationSession 可用性运行。当前 SDK 标注为 macOS 26+，较低系统仍可使用 OCR 和复制。
- 当前工程已经具备 MVP 功能闭环。后续增强方向是 Instruments 性能基线、更多语言和 Rust 算法后端。

## 发布和已知限制

- 当前构建使用 ad-hoc 签名，未配置正式 Developer ID 签名和 Apple 公证流程。正式发布前需要由项目维护者决定签名身份、团队配置和公证凭据管理方式。
- 项目目前没有许可证文件。许可证待项目维护者决定，发布到 GitHub 前请补充许可证。
- 长截图需要用户手动滚动，单次最多 30 帧，输出高度最多 200000 像素。
- 资产索引和文件默认保存在 `~/Library/Application Support/ClipForge/Assets`。应用删除资产时会同时删除由 AssetStore 托管的图片文件。
