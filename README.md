<div align="center">
  <img src="Packaging/Luma-icon-final.png" alt="Luma app icon" width="112" />
  <h1>Luma</h1>
  <p>Native screenshots, scrolling capture, pinning, and screen recording for macOS.</p>
  <p><strong>English</strong> | <a href="README.zh-CN.md">简体中文</a></p>
  <p>
    <img src="https://img.shields.io/badge/macOS-14%2B-168aad?style=flat-square&amp;logo=apple&amp;labelColor=4a5054" alt="macOS 14 or later" />
    <img src="https://img.shields.io/badge/Swift-6-f05138?style=flat-square&amp;logo=swift&amp;logoColor=white&amp;labelColor=4a5054" alt="Swift 6" />
    <a href="Rust/README.md"><img src="https://img.shields.io/badge/Rust-shot--stitch-c76b42?style=flat-square&amp;logo=rust&amp;labelColor=4a5054" alt="Rust stitching engine" /></a>
    <a href="LICENSE"><img src="https://img.shields.io/badge/license-MITNC--1.1-b54255?style=flat-square&amp;labelColor=4a5054" alt="License: MITNC-1.1" /></a>
  </p>
  <p>
    <a href="#screenshots">Screenshots</a> · <a href="#installation">Installation</a> · <a href="#quick-start">Quick start</a> · <a href="#user-guide">User guide</a> · <a href="#development-and-testing">Development and testing</a>
  </p>
</div>

Luma lives in the Mac menu bar. Press <kbd>⌃⌘2</kbd> to freeze the screen, then drag to select a region or click a highlighted window. Copy the screenshot, save it, or pin it above other windows. You can also redact sensitive details or extract text before sharing.

Luma uses ScreenCaptureKit for capture and recording, AppKit and SwiftUI for the interface, and Rust to stitch scrolling screenshots. Text recognition and sensitive content detection run on your Mac.

> [**Download Luma for Apple silicon**](https://github.com/xuzihan0823/Luma/releases/latest) · macOS 14 or later. Apple Translation requires macOS 26 or later and the relevant language packs. On earlier versions, you can still use local text recognition and third-party translation services.

## Screenshots

<table>
  <tr>
    <td width="50%" align="center">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/preview-dark.webp">
        <img src="docs/screenshots/preview-light.webp" alt="A captured page with tools to redact, pin, copy, save, extract text, or translate" width="98%">
      </picture>
      <br>
      <strong>Capture preview</strong>
    </td>
    <td width="50%" align="center">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/translation-dark.webp">
        <img src="docs/screenshots/translation-light.webp" alt="The same page with Chinese translations in place of the English text" width="100%">
      </picture>
      <br>
      <strong>Image translation</strong>
    </td>
  </tr>
  <tr>
    <td width="50%" align="center">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/redaction-dark.webp">
        <img src="docs/screenshots/redaction-light.webp" alt="Contact details hidden with pixelation and a solid brush stroke" width="84%">
      </picture>
      <br>
      <strong>Redaction tools</strong>
    </td>
    <td width="50%" align="center">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/history-dark.webp">
        <img src="docs/screenshots/history-light.webp" alt="Recent screenshots in a sidebar with the selected capture open on the right" width="100%">
      </picture>
      <br>
      <strong>Screenshot history</strong>
    </td>
  </tr>
</table>

## Features

| Feature | What you can do |
| --- | --- |
| Screenshots | Select a region, click a window, or capture the display under the pointer. Window capture excludes other windows that overlap the one you select. |
| Scrolling capture | Scroll vertically or horizontally and watch the preview grow. Reverse direction, pause, resume, or start over from the current view. |
| Pinning | Keep a screenshot above other windows. Drag to move it, scroll or pinch to zoom, and right-click to extract text, translate, or redact. |
| Smart redaction | Detect sensitive text, QR codes, and faces locally. Click a suggestion, draw a rectangle, or paint with a brush. Choose pixelation, Gaussian blur, frosted glass, or a solid fill. |
| Text recognition (OCR) | Use Vision to extract text. Keep the original line breaks or let Luma organize paragraphs and tables. Edit and copy each layout independently. |
| Translation | Use Apple Translation, DeepL, Google Translate, or an OpenAI-compatible API, including the Gemini preset. View each passage with its translation or overlay the translation on the screenshot. |
| Screen recording | Record a display, window, or region to MP4 at 30 or 60 fps. Set a countdown, pause and resume, and mix system audio with microphone input. |
| Screenshot history | Browse thumbnails, copy, save, pin, redact, extract text, or translate. Delete multiple screenshots at once or set a retention period. |

## Installation

On a Mac with Apple silicon, download the DMG from [GitHub Releases](https://github.com/xuzihan0823/Luma/releases/latest). Open it, drag **Luma** to **Applications**, then launch Luma from there.

### Build from source

Install Xcode with the macOS 26 SDK or later, Swift 6, and Rust 1.88 or later with Cargo. Rust is only needed at build time.

```bash
git clone https://github.com/xuzihan0823/Luma.git
cd Luma
./build-app.sh
```

The script builds the Rust static library and Swift release executable, then creates `Luma.app` in the repository root. Move it to Applications and open it. Look for the Luma icon in the menu bar.

Running the script again replaces `Luma.app` in the repository root. By default, the script uses an ad hoc signature and skips Apple notarization. If you rebuild often, set `CODESIGN_IDENTITY` to the same Apple Development identity each time and keep the app in the same location to reduce repeated permission prompts.

### First launch

Luma follows your system language by default. In **Settings → General → Interface Language**, choose Simplified Chinese, Traditional Chinese, English, Japanese, or Korean. This setting leaves your translation languages unchanged.

1. Click **Open System Settings** to open System Settings. If you skipped setup earlier, choose **Screen Recording Access Required…** from the Luma menu.
2. In **System Settings → Privacy & Security**, open the screen recording permissions list and enable Luma. If it’s missing, click **+** and select the installed `Luma.app`.
3. Return to Luma and click **Check Again** to check again. If prompted, click **Restart** to restart Luma.

Screenshots only require screen recording permission. Luma requests microphone access when you start a recording with microphone input enabled.

## Quick start

Try pinning a reference while you work. Press <kbd>⌃⌘2</kbd>, drag over the content you need, then press <kbd>⌘P</kbd>. Move the pin to a corner of the screen. It stays visible when you switch apps. Press <kbd>Esc</kbd> on the pin to close it.

| Default shortcut | Menu command | How to use it |
| --- | --- | --- |
| <kbd>⌃⌘2</kbd> | Capture Region (区域截图) | Drag to select a region or click a highlighted window. |
| <kbd>⌃⌘3</kbd> | Capture Full Screen (全屏截图) | Move the pointer to the desired display before pressing the shortcut. |
| <kbd>⌃⌘4</kbd> | Capture Window (窗口截图) | Point to a window and click to capture it. |
| <kbd>⌃⌘5</kbd> | Scrolling Capture (滚动长截图) | Select a scrollable area and scroll inside the blue outline. |
| <kbd>⌃⌘6</kbd> | Record Screen… (屏幕录制…) | Choose a display, window, or region, then start recording. |

`⌃` means Control and `⌘` means Command. If a shortcut conflicts with another app, open **Settings → Shortcuts** (设置 → 快捷键) and click **Record** to record a new combination. All five commands are also available from the menu bar.

In the screenshot preview or with one screenshot selected in history, press <kbd>⌘C</kbd> to copy, <kbd>⌘S</kbd> to save, <kbd>⌘P</kbd> to pin, <kbd>⌘B</kbd> to redact, <kbd>⌘O</kbd> to extract text, or <kbd>⌘T</kbd> to translate.

## User guide

### Capture a long page or a wide spreadsheet

Luma stitches vertically by default. For a wide spreadsheet, click the double arrow at the top of the preview sidebar before scrolling to switch to horizontal capture. The direction locks once the image starts growing. Resetting discards the stitched portion.

Scroll slowly inside the selection and watch the preview. If Luma warns about repeating content or fast scrolling, ease back to the last successful position and continue. Click Copy or Save to finish. The upper limit is 200,000 pixels along the scrolling axis. The selection size and memory budget may lower that limit.

### Review and translate text

Click **Extract Text** (提取文字) to review the original line breaks or switch to the smart layout. Press <kbd>⌘↩</kbd> to copy the full text. Leave the text window open when translating the same screenshot to use your edits from the current layout.

Choose a service and target language under **Settings → Translate** (设置 → 翻译).

- **Apple Translation** — If a language pack is missing, click **Download Languages…** and follow the prompts.
- **OpenAI-compatible APIs** — Enter the base URL and API key. Click **Add Model** to pick a model from the list or enter its ID manually. Select a default model and save. Switching models in the translation panel leaves the default unchanged.
- **Test requests** — **Test Translation** sends sample text. **Test All** tests each listed model in turn. Third-party providers may charge for these requests.

Clicking **Translate** (翻译) on a screenshot starts translation immediately. Luma splits long passages into batches and displays partial results when the model supports streaming. Press <kbd>⌘↩</kbd> in the translation panel to start or stop. Use the bilingual view if you edited the source text or the translation no longer lines up with the image.

> **Privacy** — Extracting text alone never starts translation. When you use a third-party service, Luma sends the text to that service and keeps the screenshot on your Mac. API keys are stored in macOS Keychain.

### Redact a screenshot and manage the original

Click **Blur** (模糊) to open the editor. Detection boxes are suggestions. Click a box to apply redaction. For account details or API keys, use an opaque solid fill and zoom in to check the result before sharing.

Copy and Save export the redacted image. Clicking **Done** (完成) adds a new image to history. **The original may still be in your history.** To remove it, select it in **Screenshot History** (截图历史…), press <kbd>⌘⌫</kbd>, and confirm.

Luma stores screenshot history in `~/Library/Application Support/ClipForge/Assets`. New screenshots are kept for 7 days by default. Under **Settings → General** (设置 → 通用), you can choose 1 day, 30 days, or indefinite retention. Clearing history also removes older entries and originals that haven’t loaded yet. Luma skips screenshots in use and leaves separately saved copies intact.

### Record and recover video

Recordings are silent by default and saved to `~/Movies/Luma`. Open **Settings → Recording** (设置 → 录制) to change quality, frame rate, countdown, or destination. You can record system audio, microphone input, or both.

The control bar warns you if an audio source stops delivering audio for 5 seconds. Video and other audio sources continue as long as screen capture is running. If you select a microphone and it disconnects, Luma won’t switch to another device automatically.

After an interruption, relaunch Luma or choose **Recover Recordings…** from the menu bar to preview and recover video segments already written to disk. The final segment may be incomplete. Very short recordings may have no recoverable footage.

## Development and testing

The Swift package and executable are both named `Luma`. Build the static library for your architecture before the first Swift build, after cleaning `.build`, or after changing Rust code.

```bash
./build-stitch.sh
swift build
swift test
```

| Resource | Contents |
| --- | --- |
| [LumaApp](Sources/LumaApp/) | Menu bar, windows, permissions, capture, recording, and Vision integration |
| [LumaCore](Sources/LumaCore/) | Capture sessions, history storage, text layout, translation services, and recording timeline |
| [Rust engine notes (Chinese)](Rust/README.md) | Stitching, thumbnails, streaming PNG export, Rust tests, and scrolling capture replay |
| [Tests](Tests/) | Swift tests and scrolling capture replay cases |
| [Packaging script](build-app.sh) | Build paths, app resources, code signing, and verification |

## Contributing

[Report an issue](https://github.com/xuzihan0823/Luma/issues) or open a pull request. For bug reports, include your macOS version, steps to reproduce, and the expected result. For multi-display issues, include the display arrangement and scaling settings. Remove personal information and credentials from screenshots and logs before posting.

## Acknowledgments and license

Thanks to the authors and contributors of [Mark Shot](https://github.com/jswysnemc/mark-shot). Luma’s scrolling capture engine uses its `shot-stitch` and `shot-image` libraries under the [MIT license](Rust/vendor/LICENSE-MIT). The [integration notes (Chinese)](Rust/README.md) document the upstream version and local changes.

Luma’s own code and documentation are available under [MITNC-1.1 (MIT + No Capture)](LICENSE). This source-available license permits commercial use subject to its terms. Section 2 defines which parties are excluded. Third-party components retain their original licenses.

## Links

- [LINUX DO](https://linux.do/)
