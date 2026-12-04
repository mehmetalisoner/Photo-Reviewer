#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
destination="${1:-$PWD/build}"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
native_stage="$stage"
source Native/prepare.sh
prepare_encoder
app="$stage/Photo Review.app"
mkdir -p "$app/Contents/Frameworks" "$app/Contents/Resources/SigLIP2" "$app/Contents/Resources/Licenses" "$app/Contents/MacOS" "$destination/module-cache"
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macos14.0" -module-cache-path "$destination/module-cache" -O -parse-as-library Sources/*.swift "${encoder_flags[@]}" -o "$app/Contents/MacOS/PhotoReview"
cp "$deps"/{vision.onnx,text.onnx,text384.onnx,tokenizer.model} "$app/Contents/Resources/SigLIP2/"
cp "$runtime_path" "$app/Contents/Frameworks/$runtime_name"
codesign --force --sign - "$app/Contents/Frameworks/$runtime_name"
cp "$deps/LICENSE" "$app/Contents/Resources/Licenses/ONNXRuntime.txt"
cp "$deps/ThirdPartyNotices.txt" Native/Notices.txt "$app/Contents/Resources/Licenses/"
cp "$deps/sentencepiece-0.2.1/sentencepiece/LICENSE" "$app/Contents/Resources/Licenses/Apache-2.0.txt"
mkdir -p "$stage/PhotoReviewWorker"
cp PhotoReviewWorker/{worker.py,requirements.txt,Install-Windows.cmd,setup.sh,README.md} "$stage/PhotoReviewWorker/"
ditto -c -k --keepParent --norsrc --noextattr "$stage/PhotoReviewWorker" "$app/Contents/Resources/PhotoReviewWorker.zip"
cp AppIcon.icns "$app/Contents/Resources/"
cp Info.plist "$app/Contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
ditto -c -k --keepParent --norsrc --noextattr "$app" "$destination/Photo Review.zip"
