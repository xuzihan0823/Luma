<div align="center">
  <img src="Packaging/Luma-icon-final.png" alt="Luma 应用图标" width="112" />
  <h1>Luma</h1>
  <p>macOS 原生截图、滚动长截图、贴图与录屏工具。</p>
  <p><a href="README.md">English</a> | <strong>简体中文</strong></p>
  <p>
    <img src="https://img.shields.io/badge/macOS-14%2B-168aad?style=flat-square&amp;logo=apple&amp;labelColor=4a5054" alt="macOS 14 及以上" />
    <img src="https://img.shields.io/badge/Swift-6-f05138?style=flat-square&amp;logo=swift&amp;logoColor=white&amp;labelColor=4a5054" alt="Swift 6" />
    <a href="Rust/README.md"><img src="https://img.shields.io/badge/Rust-shot--stitch-c76b42?style=flat-square&amp;logo=rust&amp;labelColor=4a5054" alt="Rust 长截图引擎" /></a>
    <a href="LICENSE"><img src="https://img.shields.io/badge/license-MITNC--1.1-b54255?style=flat-square&amp;labelColor=4a5054" alt="许可证 MITNC-1.1" /></a>
  </p>
  <p>
    <a href="#界面预览">界面预览</a> · <a href="#安装">安装</a> · <a href="#快速开始">快速开始</a> · <a href="#使用指南">使用指南</a> · <a href="#开发与测试">开发与测试</a>
  </p>
</div>

Luma 常驻 Mac 菜单栏。按下 <kbd>⌃⌘2</kbd> 冻结画面，拖动框选区域，或单击高亮的窗口。截完就能复制、保存、贴到屏幕上，也可以先遮住敏感信息，或提取图片里的文字。

截图和录屏使用 ScreenCaptureKit，界面使用 AppKit 和 SwiftUI，长截图由 Rust 引擎拼接。文字识别和敏感信息检测都在本机完成。

> [**下载 Apple 芯片版 Luma**](https://github.com/xuzihan0823/Luma/releases/latest) · 适用于 macOS 14 及以上版本。Apple 系统翻译需要 macOS 26 及以上和对应的语言包。较早版本可使用本地文字识别和第三方翻译服务。

## 界面预览

<table>
  <tr>
    <td width="50%" align="center">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/preview-dark.webp">
        <img src="docs/screenshots/preview-light.webp" alt="湖畔游记截图，底部工具栏可打码、贴图、复制、保存、提取文字或翻译" width="98%">
      </picture>
      <br>
      <strong>截图预览</strong>
    </td>
    <td width="50%" align="center">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/translation-dark.webp">
        <img src="docs/screenshots/translation-light.webp" alt="同一张湖畔游记截图，中文译文覆盖在英文原文的位置上" width="100%">
      </picture>
      <br>
      <strong>原图翻译</strong>
    </td>
  </tr>
  <tr>
    <td width="50%" align="center">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/redaction-dark.webp">
        <img src="docs/screenshots/redaction-light.webp" alt="用马赛克遮住联系方式，用纯色画笔涂掉报名编号" width="84%">
      </picture>
      <br>
      <strong>截图打码</strong>
    </td>
    <td width="50%" align="center">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/history-dark.webp">
        <img src="docs/screenshots/history-light.webp" alt="左侧列出最近的截图，右侧显示选中图片的预览和操作工具栏" width="100%">
      </picture>
      <br>
      <strong>截图历史</strong>
    </td>
  </tr>
</table>

## 功能

| 类别 | 支持的操作 |
| --- | --- |
| 截图 | 框选区域、单击选取窗口、截取鼠标所在的显示器。单独截取窗口时，遮在它前面的其他窗口不会入镜。 |
| 滚动长截图 | 手动上下或左右滚动，实时预览拼接结果。可反向延伸、暂停、继续或从当前画面重新开始。 |
| 贴图 | 将截图置顶，拖动调整位置，用滚轮或双指捏合缩放。右键可再次提取文字、翻译或打码。 |
| 智能打码 | 在本机识别敏感文字、二维码和人脸。点选、框选或用画笔涂抹，支持马赛克、高斯模糊、毛玻璃和纯色。 |
| 文字识别（OCR） | 使用 Vision 提取文字，保留原始行或智能整理段落和表格。两种排版可分别编辑和复制。 |
| 翻译 | 支持 Apple 系统翻译、DeepL、Google Translate 和 OpenAI 兼容接口（含 Gemini 预设）。可双语对照，或在原图上查看译文。 |
| 屏幕录制 | 以 30 或 60 fps 录制全屏、窗口或区域，保存为 MP4。支持倒计时、暂停续录、系统声音和麦克风混录。 |
| 截图历史 | 按缩略图浏览，选中后可复制、另存、贴图、打码、提取文字或翻译。支持多选删除和到期自动清理。 |

## 安装

使用 Apple 芯片的 Mac 可在 [GitHub Releases](https://github.com/xuzihan0823/Luma/releases/latest) 下载 DMG。打开安装包，将 **Luma** 拖入「应用程序」，再从那里启动。

### 从源码构建

准备带有 macOS 26 或更新 SDK 的 Xcode、Swift 6 和 Rust 1.88 或更高版本（含 Cargo）。Rust 只在构建时需要。

```bash
git clone https://github.com/xuzihan0823/Luma.git
cd Luma
./build-app.sh
```

脚本会编译 Rust 静态库和 Swift 发布版本，在仓库根目录生成 `Luma.app`。将它移到「应用程序」文件夹后打开，菜单栏会出现 Luma 图标。

再次打包会替换仓库根目录下的 `Luma.app`。脚本默认使用临时签名，未经过 Apple 公证。经常在本机重建时，建议通过 `CODESIGN_IDENTITY` 指定固定的 Apple Development 签名身份，并保持安装位置不变，减少重复授权。

### 首次授权

界面语言默认跟随系统。可以在「设置 → 通用 → 界面语言」切换简体中文、繁體中文、English、日本語或 한국어，不影响翻译的源语言和目标语言。

1. 在 Luma 的引导中点「前往系统设置授权」。如果之前选了「稍后设置」，可从菜单栏点击「屏幕录制权限未开启，点此设置…」。
2. 在「系统设置 → 隐私与安全性」的屏幕录制权限列表中开启 Luma。如果列表里没有它，点「+」选择刚安装的 `Luma.app`。
3. 回到引导点「重新检查」，如有提示，点「重启以生效」。

截图只需屏幕录制权限。选择包含麦克风的声音模式后，Luma 会在开始录制时请求麦克风权限。

## 快速开始

试着截一段需要反复对照的内容。按 <kbd>⌃⌘2</kbd> 框选它，再按 <kbd>⌘P</kbd> 贴到屏幕一角。切换到其他应用时，贴图仍在上方。用完按 <kbd>Esc</kbd> 关闭贴图。

| 默认全局快捷键 | 菜单栏操作 | 使用方法 |
| --- | --- | --- |
| <kbd>⌃⌘2</kbd> | 区域截图 | 拖动框选，或单击高亮窗口 |
| <kbd>⌃⌘3</kbd> | 全屏截图 | 先把鼠标移到要截取的显示器 |
| <kbd>⌃⌘4</kbd> | 窗口截图 | 移动鼠标选择窗口，单击截取 |
| <kbd>⌃⌘5</kbd> | 滚动长截图 | 框选可滚动的区域，在蓝框内滚动 |
| <kbd>⌃⌘6</kbd> | 屏幕录制… | 选择全屏、窗口或区域，再开始录制 |

`⌃` 是 Control，`⌘` 是 Command。快捷键冲突时，可在「设置 → 快捷键」点「录入」更换组合键，也可以直接使用菜单栏。

在截图预览或截图历史中选中一张图后，按 <kbd>⌘C</kbd> 复制、<kbd>⌘S</kbd> 保存、<kbd>⌘P</kbd> 贴图、<kbd>⌘B</kbd> 打码、<kbd>⌘O</kbd> 提取文字、<kbd>⌘T</kbd> 翻译。

## 使用指南

### 拼接长网页或宽表格

默认纵向拼接。要截一张宽表格，在滚动前点预览侧栏顶部的双箭头切换为横向。长图开始增长后方向锁定，重置会丢弃已拼接的部分。

在选区内缓慢滚动，观察侧栏预览。如果提示画面重复或滚动过快，慢慢滚回上一次拼接成功的位置，再继续。点「复制」或「保存」即可结束拼接。滚动方向最长为 200,000 像素，实际长度还取决于选区尺寸和内存预算。

### 校对文字与翻译

只想复制文字时，点「提取文字」，在「原始排版」或「智能排版」下校对，按 <kbd>⌘↩</kbd> 复制全文。保持提取窗口打开，再翻译同一张截图，Luma 会使用当前排版下校对过的文字。

在「设置 → 翻译」选择服务和目标语言。

- **Apple 系统翻译**缺少语言包时，点「下载语言包…」，按提示安装所需语言。
- **OpenAI 兼容接口**需要填写 Base URL 和 API Key。点「添加模型」从列表选择或手动输入模型 ID，选好默认模型后保存。面板里临时切换模型不会更改默认值。
- **测试翻译**会发送示例文字。「逐个测试」会依次请求列表中的模型，第三方服务可能收费。

点截图上的「翻译」会直接开始翻译。长文自动分批处理，支持流式输出的模型会逐步显示译文。在翻译面板按 <kbd>⌘↩</kbd> 开始或停止。编辑过原文或译文无法对齐时，请用「双语对照」查看结果。

> **数据去向**　仅提取文字不会发起翻译。使用第三方翻译时，Luma 将待译文字发给所选服务，截图留在本机。API Key 存放在 macOS 钥匙串中。

### 打码与管理原图

点「模糊」进入编辑器。识别框只标出可能需要遮挡的位置，点选后才会打码。账号、密钥等内容建议用不透明纯色覆盖，放大检查后再分享。

复制或保存会导出打码后的图片。点「完成」会将结果作为新图加入历史，**打码前的原图仍可能保留**。要删除原图，在「截图历史…」中选中它，按 <kbd>⌘⌫</kbd> 并确认。

截图历史保存在 `~/Library/Application Support/ClipForge/Assets`。新截图默认保留 7 天，可在「设置 → 通用」改为 1 天、30 天或永久保留。「清空历史」也会删除旧版记录和未加载的原图，跳过正在使用的截图，保留另存的副本。

### 录制与恢复视频

录屏默认静音，保存到 `~/Movies/Luma`。在「设置 → 录制」可调整画质、帧率、倒计时和保存位置，也可选择录制系统声音、麦克风或两者混录。

某个音源连续 5 秒没有提供音频时，控制条会提示中断。只要屏幕采集正常，画面和其他音源就会继续录制。指定的麦克风断开后，Luma 不会自动改用其他设备。

如果录制意外中断，重新启动 Luma，或从菜单栏选择「恢复未完成的录屏…」，预览并恢复已经写入的片段。结尾可能缺失，过短的录屏可能没有可恢复的画面。

## 开发与测试

Swift 包和可执行文件均命名为 `Luma`。首次构建、清理 `.build` 或修改 Rust 源码后，先生成当前架构的静态库。

```bash
./build-stitch.sh
swift build
swift test
```

| 入口 | 内容 |
| --- | --- |
| [LumaApp](Sources/LumaApp/) | 菜单栏、窗口交互、系统权限、截图、录屏和 Vision 识别 |
| [LumaCore](Sources/LumaCore/) | 截图会话、历史存储、文字排版、翻译服务和录制时间线 |
| [Rust 引擎说明](Rust/README.md) | 长图拼接、历史缩略图、分条导出 PNG、Rust 测试和长截图回放 |
| [测试](Tests/) | Swift 测试和长截图回放用例 |
| [打包脚本](build-app.sh) | 构建目录、应用资源、签名和校验 |

## 参与贡献

欢迎通过 [Issues](https://github.com/xuzihan0823/Luma/issues) 报告问题，或提交 Pull Request。请附上 macOS 版本、复现步骤和预期结果。多屏问题请注明显示器排列和缩放比例。提交截图或日志前，请移除个人信息和密钥。

## 致谢与许可

Luma 的长截图引擎基于 [Mark Shot](https://github.com/jswysnemc/mark-shot) 的 `shot-stitch` 和 `shot-image`，感谢上游作者和贡献者。这两个库按 [MIT 许可证](Rust/vendor/LICENSE-MIT) 使用。上游版本和本地改动见[集成说明](Rust/README.md)。

Luma 自有代码和文档采用 [MITNC-1.1（MIT + No Capture）](LICENSE) 源码可用许可证。符合条款的使用者可将其用于商业用途，排除对象见许可证第 2 条。第三方组件保留各自的原有许可。

## 友情链接

- [LINUX DO](https://linux.do/)
