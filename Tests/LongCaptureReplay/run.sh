#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
./build-stitch.sh
cargo build --manifest-path Rust/Cargo.toml --locked --offline --release \
    --example scroll_frames --target-dir .build/stitch
out=.build/stitch/replay
mkdir -p "$out"
swiftc -O -swift-version 6 -module-name LumaCore -emit-module -emit-library -static \
    -emit-module-path "$out/LumaCore.swiftmodule" -o "$out/libLumaCore.a" \
    Sources/LumaCore/{InterfaceLanguage,Models,LongCaptureStitcher}.swift
swiftc -O -swift-version 6 -I "$out" -I Sources/CShotStitch/include \
    "$out/libLumaCore.a" .build/stitch/release/libluma_stitch.a \
    Sources/LumaApp/ImageOverlapDetector.swift Tests/LongCaptureReplay/Replay.swift \
    -o "$out/replay"
.build/stitch/release/examples/scroll_frames | "$out/replay"
