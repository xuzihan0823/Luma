#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
./build-stitch.sh
cargo build --manifest-path Rust/Cargo.toml --locked --offline --release \
    --example scroll_frames --target-dir .build/stitch
out=.build/stitch/replay
mkdir -p "$out"
swiftc -O -swift-version 6 -module-name ClipForgeCore -emit-module -emit-library -static \
    -emit-module-path "$out/ClipForgeCore.swiftmodule" -o "$out/libClipForgeCore.a" \
    Sources/ClipForgeCore/{Models,LongCaptureStitcher}.swift
swiftc -O -swift-version 6 -I "$out" -I Sources/CShotStitch/include \
    "$out/libClipForgeCore.a" .build/stitch/release/libluma_stitch.a \
    Sources/ClipForgeApp/ImageOverlapDetector.swift Tests/LongCaptureReplay/Replay.swift \
    -o "$out/replay"
.build/stitch/release/examples/scroll_frames | "$out/replay"
