# Luma 长截图引擎

`vendor/shot-stitch` 和 `vendor/shot-image` 来自 [Mark Shot 0.2.10](https://github.com/jswysnemc/mark-shot/tree/6500e216d4b81b9e8dd7d55cea08ec1a91a53c50/crates)，上游提交为 `6500e216d4b81b9e8dd7d55cea08ec1a91a53c50`。两库采用 [MIT 许可证](vendor/LICENSE-MIT)。打包时将版权声明放入 Luma.app/Contents/Resources。依赖仅使用本地路径。

## 集成边界

- `src/lib.rs` 直接读取 ScreenCaptureKit 选区的预乘 BGRA 像素，兼容预乘 RGBA 输入。C 头文件在 `Sources/CShotStitch/include`。Swift 的 StitchSession actor 串行持有一个不透明句柄。推帧和普通渲染只在调用期间借用外部缓冲区。
- 每帧开始时，调用者传入最后一次被 UI 接受的版本号。若上一帧因暂停、取消或完成未被 UI 采纳，下次取帧或导出会先回滚。重置和切换方向会创建独立会话。每个会话只支持撤销最近一次推帧。
- `shot-stitch/src/session.rs`、`lib.rs` 和 `long_image.rs` 增加了单步检查点与长度预算。检查点保存元数据和本次可能覆盖的一个视口，避免每帧复制整幅长图。更新上游时需要复核首帧替换、顶部插入、底部追加和已知位置修复这四处像素写入范围。
- `shot-stitch/src/algorithm.rs` 增加了周期性列表的歧义保护。两个间距大于 6 像素、评分相近且都能逐行解释重叠内容的位移会被拒绝。相同位移的重复候选不算冲突。
- 侧栏预览和切换方向读取带首尾还原的 `StitchedView`。完成时，`luma_stitch_finish_vertical` 和 `luma_stitch_finish_horizontal` 在原画布上还原首尾并转换为预乘 RGBA，同时释放撤销记录和匹配状态。此后拒绝推帧，像素只读。`LongCaptureRaster` 持有会话句柄直到像素使用完毕。竖向借用原画布生成 CGImage。横向用 `luma_transpose_rows` 分块转置到单条带，沿用 StreamingPNG，保留屏幕 ICC 配置，避免再分配全尺寸位图。连续两帧确认同一微小边缘位移时，完成操作会用最后一帧触发引擎的静止补齐，并核对增长量和方向。

## 长图预览

`src/preview.rs` 从增长方向的另一端固定采样网格，复用 Swift 保存的上一幅预览中确定未变的范围。保守排除上一视口及旧端帧覆盖区。换向、回访修复、回滚和达到缩放上限时重新采样。仅限制预览刷新频率，滚动匹配仍接收每个采样帧，暂停或停止滚动时补齐待显示的内容。

## 历史缩略图

`src/thumbnail.rs` 对 ImageIO 限制尺寸后生成的预乘 RGBA 位图做 2×2 平均，原地缩小并保留奇数尺寸的最后一行和一列。Swift 端只传入小图，负责颜色空间转换与 PNG 缓存。原始截图和 OCR 输入不经过此滤镜。

## 长图打码导出

任一边超过 8192 像素的打码 PNG 按从上到下的顺序分条导出。Core Image 使用整张图的坐标合成，Swift 将同一条带的各个分块拼到 sRGB 位图中。`src/png.rs` 把预乘 RGBA8 转成 PNG 需要的直通 Alpha，并按行执行 Sub 过滤。每行首字节为过滤器编号。输入和输出缓冲区不能重叠，Rust 不保留指针。Swift 使用系统 zlib 在整张图片内连续压缩，失败或取消时清理本次创建的临时文件。

## 在仓库根目录验证

```bash
./build-stitch.sh
swift build
swift test
cargo test --manifest-path Rust/Cargo.toml --workspace --locked --offline --release --target-dir .build/stitch
Tests/LongCaptureReplay/run.sh
```

最后一项用上游合成画面生成器回放 11 组共 1,043 帧，通过标准输入传给实际的 Swift 处理器。依次覆盖普通网页、固定栏与 Dock、半透明面板和按钮、快速滚动的半透明面板和按钮、固定列表、多栏聊天、整屏网页、视频、单加面板、单加按钮、仅固定顶栏。测试核对成图高度、拒绝帧和正文像素。正文剔除上下各一屏与视频播放区。第 4 组沿用上游的 64 像素容差，其余要求零差异。差异为 -1 表示成图不足以覆盖检查范围。耗时列统计单帧处理与缩略图生成，不含系统采集、窗口绘制和最终文件写入。
