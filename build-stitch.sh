#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")" && pwd)"
export MACOSX_DEPLOYMENT_TARGET=14.0
cargo build --manifest-path "$root/Rust/Cargo.toml" --locked --offline --release \
    --target-dir "$root/.build/stitch"
