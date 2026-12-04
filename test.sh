#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
build_dir="$(mktemp -d)"
trap 'rm -rf "$build_dir"' EXIT
native_stage="$build_dir"
source Native/prepare.sh
prepare_encoder
mkdir -p "$build_dir/bin" "$build_dir/Frameworks"
cp "$runtime_path" "$build_dir/Frameworks/$runtime_name"
export PHOTO_REVIEW_TEST_MODELS="$deps"
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macos14.0" -module-cache-path "${REVIEW_MODULE_CACHE:-$build_dir/cache}" -parse-as-library Sources/{Search,Recognition,Library,Model,VisualExamples,Semantic,Analysis,PickedPhotos,GridSelection,QuickSearch,GPUWorker}.swift Tests/Checks.swift "${encoder_flags[@]}" -o "$build_dir/bin/checks"
"$build_dir/bin/checks" "$@"
