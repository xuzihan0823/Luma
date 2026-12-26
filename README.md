# ClipForge MVP

这是 ClipForge 的 Swift 原生工程骨架。当前版本已经接入 ScreenCaptureKit 的鼠标所在显示器、区域和活动窗口截图链路，支持全局热键。菜单栏的「截图历史…」可查看以往截图，保留时间可在「设置 → 通用」调整。

在截图历史中，选中一张图后可直接提取文字（⌘O）、翻译（⌘T）、贴图（⌘P）或打码（⌘B）。按住 ⌘ 或 ⇧ 可多选，按 ⌘⌫ 删除所选项。「清空历史」会包含旧版记录和打码前的原图。确认后永久删除，跳过其他窗口正在使用的截图，保留另存的副本。

历史列表每次加载 50 张，滚动到底部继续加载。新截图会在后台生成小尺寸预览，旧截图在查看时生成。缩略图随对应的历史图片一起清理。「清空历史」包含尚未加载的记录。

复制和另存大图会在后台处理。另存先选择位置，写完后才替换目标文件。耗时较长时可在进度窗口取消，系统已开始的最后一次提交无法撤回。

截图结果工具栏提供贴图、复制、保存、提取文字、翻译和智能模糊操作。编辑器在本机使用 Vision 检测文字、敏感信息、二维码和人脸，使用 Core Image 生成非破坏性遮蔽并把结果保存为新的派生 PNG。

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
- `Sources/ClipForgeApp/OCRResultPanel.swift` 提供原始排版与智能排版两份可编辑的 OCR 文字。
- `Sources/ClipForgeApp/TranslationResultPanel.swift` 管理翻译、双语对照与原图覆盖视图。
- `Sources/ClipForgeCore/TranslationService.swift` 定义可注入的翻译请求、结果、错误和请求序列门控。
- `Sources/ClipForgeCore/AppSettings.swift` 定义通用保存路径与翻译偏好持久化模型。
- `Sources/ClipForgeCore/TranslationProviders.swift` 实现 OpenAI 兼容接口、DeepL 和 Google Translate 翻译适配器。
- `Sources/ClipForgeApp/KeychainStore.swift` 使用 macOS 钥匙串按服务商独立保存翻译 API Key。
- `Sources/ClipForgeApp/TranslationServiceRouter.swift` 按当前设置动态路由 Apple 系统翻译与第三方翻译服务。
- `Sources/ClipForgeApp/ResultActions.swift` 负责图片复制、保存（支持默认保存目录）和 OCR 文字复制。
- `Sources/ClipForgeApp/GlobalHotKeyManager.swift` 注册 Cmd + Shift + 2/3/4/5 全局快捷键。
- `Sources/ClipForgeApp/SettingsWindowController.swift` 提供统一多标签设置窗口（通用、快捷键、翻译）。
- `Sources/ClipForgeApp/HotKeySettingsController.swift` 提供设置窗口中的快捷键配置标签页视图。
- `Sources/ClipForgeCore/PixelCoordinateMapper.swift` 处理 Retina 选区到像素坐标的转换。
- `Sources/ClipForgeApp/WindowSelectionOverlay.swift` 提供窗口高亮和点击选择。
- `Sources/ClipForgeApp/ManualLongCaptureController.swift` 提供固定选区外边框高亮、侧边实时缩略图与长度预览、上下滚动自动拼接以及复制/保存/贴纸/OCR 一键完成流程。
- `Sources/ClipForgeCore/LongCaptureStitcher.swift` 提供长图内存预算，并保留原 Swift 匹配基线。
- `Sources/ClipForgeApp/ImageOverlapDetector.swift` 通过 C 接口调用 [Rust 拼接引擎](Rust/README.md)，生成缩略图和全分辨率结果。
- `Sources/ClipForgeApp/CaptureResultToolbar.swift` 在每次截图完成后提供复制、保存、贴纸和 OCR 操作。
- `Sources/ClipForgeCore/RedactionModels.swift` 定义 Top-Left 归一化坐标、非破坏性遮蔽文档、样式与来源。
- `Sources/ClipForgeCore/SensitiveTextDetector.swift` 在本地识别手机号、邮箱、证件号、银行卡、网络地址和常见密钥。
- `Sources/ClipForgeCore/RedactionSettings.swift` 持久化最近使用的模糊样式、强度和画笔参数。
- `Sources/ClipForgeApp/SmartRedactionDetector.swift` 使用 Vision 异步检测文字、敏感子串、二维码和人脸。
- `Sources/ClipForgeApp/RedactionRenderer.swift` 共享 Metal Core Image 上下文，支持全分辨率导出和超长截图分块保护。
- `Sources/ClipForgeApp/BlurEditorWindowController.swift` 提供智能模糊编辑窗口，并把派生 PNG 注册为最新资产。
- `Tests/ClipForgeCoreTests` 验证纯 Swift 核心契约。

## 验证

```bash
./build-stitch.sh
swift build
swift test
```

项目要求 macOS 14 或更高版本、Swift 6 和支持 Rust 2024 及 let chains 的稳定版 Rust 工具链（建议 1.95 或更新）。首次构建、清理 .build 或修改 Rust 源码后，需先执行 `./build-stitch.sh` 离线生成当前架构的静态库。CI 和打包脚本已包含此步骤。最终应用运行时无需安装 Rust。

长截图对照测试使用 `Tests/LongCaptureReplay/run.sh`，详见 [长截图引擎说明](Rust/README.md)。

## 打包和权限

使用 `./build-app.sh` 生成并签名 `Luma.app`。脚本默认使用 ad-hoc 签名。需要签名身份时通过 `CODESIGN_IDENTITY` 传入，需要不同构建目录时通过 `BUILD_PATH` 传入。仓库不包含 Developer ID、证书或公证凭据。

应用是菜单栏应用，首次启动时会显示屏幕录制权限引导。引导会先说明权限用途，再由你点击“打开系统设置”触发系统请求并打开权限页面。这个权限用于读取屏幕内容并生成截图，截图保存在本机。

在系统设置中，请打开“隐私与安全性”里的“屏幕录制”或名称相近的项目。如果列表中没有 ClipForge，请点击“+”并选择当前的 `Luma.app`。完成后回到引导窗口，点击“重新检查权限”。窗口获得焦点或应用从后台回到前台时也会自动刷新状态。部分 macOS 版本在刚授权后需要重新启动应用。

屏幕录制权限关闭时，菜单栏会显示警告，可点开权限引导。选「稍后设置」后，启动时不再反复弹窗。恢复授权后若再次失效，Luma 会在下次启动时提醒一次。

截图只需屏幕录制权限。在「设置 → 录制」中选择包含麦克风的声音模式后，可使用系统默认输入或指定设备。开始录制时才请求麦克风权限，录制控制条会显示输入电平。固定设备断开后不会自动改用其他麦克风。

录制中某个音源连续 5 秒未提供音频时，控制条会提示中断。只要屏幕采集仍在运行，画面和其余音源就会继续录制。缺失部分补静音，收到有效音频后自动恢复。

保存位置剩余空间低于 1 GB 时，开始前会提示，录制中每 5 秒检查一次。意外退出后，重新启动 Luma 或从菜单栏选择「恢复未完成的录屏…」，可以预览已写入的视频片段并恢复到原文件夹。末尾尚未写完的片段可能丢失，录制过短时可能没有可播放画面。无法播放的文件仍会保留，只有确认后才移到废纸篓。

## 当前边界

- 长截图默认纵向拼接。开始滚动前，可点击原生预览侧栏顶部的双箭头切换横向或纵向。开始增长后方向锁定，重置后可切换。
- 拼接器支持双向延展、历史位置重访、固定栏检测和浮层修复。出现匹配警告时请缓慢滚回上一位置。
- 系统翻译入口按当前 SDK 的 TranslationSession 可用性运行。当前 SDK 标注为 macOS 26+，较低系统仍可使用 OCR、复制或切换到第三方翻译服务。
- 翻译支持 Apple `TranslationSession` 以及 OpenAI 兼容接口、DeepL、Google Translate 适配器。可在菜单栏「设置…（⌘,）」的「翻译」标签页中配置服务商、API Key（加密存于 macOS 钥匙串）与默认语言，并支持「测试翻译」。
- 选择「OpenAI 兼容接口」后，填写 Base URL 和 API Key，点「添加模型」会自动请求该接口的 `GET /models`。可搜索并添加多个模型，也可手动输入模型 ID。接口不提供列表时仍可手动添加。模型列表按服务地址和路径分别保存，密钥按协议、主机和端口存入钥匙串。
- 点击模型名选择默认模型，再点「保存」。点击截图的「翻译」时，Luma 会先在本地识别并整理文字，再将文字发给默认模型。仅提取文字不会发起翻译。
- 同一张截图的提取和翻译共用识别任务。提取窗口仍打开时，翻译使用当前排版下的原文和修改。编辑原文后旧坐标不再用于覆盖译文。最近一份识别结果仅在内存中短暂复用，两个窗口都关闭后清空。
- 「OpenAI 兼容接口」内的 Gemini 预设使用 Google 的兼容地址，初始模型为 `models/gemini-3.1-flash-lite`。在翻译面板里临时切换已添加的模型或目标语言后，点「翻译」重新请求，保存的默认模型保持不变。
- 每批最多 1,600 个字符或 24 行，按顺序请求。OpenAI 兼容服务支持流式输出时实时显示，其他服务按批更新。「⌘↩」可开始或停止，所有批次完成后才允许复制整份译文。识别时更换服务或保存设置，需要再次点「翻译」确认。
- 「双语对照」按原文和译文配对，行数不匹配时保留整批对照。「原图覆盖」利用 OCR 位置在本地预览，可双指缩放。编辑原文或无法对齐时禁用覆盖。覆盖不会上传或改写截图，过长译文可在双语对照查看全文。
- 模型行的「测试」只测该模型，底部「测试翻译」使用默认模型。「逐个测试」依次向列表中的模型发送固定例句，单个失败后继续，可随时停止。测试可能产生费用，成功表示接口返回了非空译文，翻译质量需自行判断。
- 智能模糊支持马赛克、高斯模糊、毛玻璃和纯色遮蔽，编辑文档带撤销/重做，超大图导出按局部裁剪处理以避开 Metal 纹理上限。
- 当前工程已经具备 MVP 功能闭环。后续增强方向是 Instruments 性能基线、更多语言和长图性能优化。

## 发布和已知限制

- 当前构建使用 ad-hoc 签名，未配置正式 Developer ID 签名和 Apple 公证流程。正式发布前需要由项目维护者决定签名身份、团队配置和公证凭据管理方式。
- 项目目前没有许可证文件。许可证待项目维护者决定，发布到 GitHub 前请补充许可证。
- 长截图需要用户手动滚动，无固定帧数上限。滚动方向长度最多 200000 像素，并受位图内存预算约束。
- 资产索引和文件默认保存在 `~/Library/Application Support/ClipForge/Assets`。应用删除资产时会同时删除由 AssetStore 托管的图片文件。
