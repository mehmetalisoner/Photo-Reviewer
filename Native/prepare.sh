# Sourced by build.sh and test.sh. Both use the same pinned, local inference runtime.
prepare_encoder() {
    deps="${PHOTO_REVIEW_DEPS:-$PWD/build/semantic-deps}"
    mkdir -p "$deps"
    deps="$(cd "$deps" && pwd)"
    local repo=https://huggingface.co/onnx-community/siglip2-base-patch16-224-ONNX/resolve/ba1f3b0843f24bc5417d38e19c37b287d719b2f4
    fetch_asset "$repo/onnx/text_model_int8.onnx" text.onnx 3a0603d3a00c05a80a6ded4743c16aaac7b1e62cdcc7e362e7ce418659b96400
    fetch_asset https://huggingface.co/onnx-community/siglip2-base-patch16-384-ONNX/resolve/99f5d40afb5331b81eecee4bb02c360fbb9cdf8a/onnx/text_model_int8.onnx text384.onnx 30a94b43b9ddc39c04ab67f80cba4b808262682b2fa1a2a8b924bf1e7bd84c61
    fetch_asset "$repo/onnx/vision_model_uint8.onnx" vision.onnx 5f2b401c1a4fc095702a5d45348e17ad46c4f87064085365b43c6e8eaa5c0070
    fetch_asset "$repo/tokenizer.model" tokenizer.model 61a7b147390c64585d6c3543dd6fc636906c9af3865a5548f27f31aee1d4c8e2
    fetch_asset https://api.nuget.org/v3-flatcontainer/microsoft.ml.onnxruntime/1.23.2/microsoft.ml.onnxruntime.1.23.2.nupkg ort.zip 25fe172f7fcdf34f2b5b02c8b997f6b88abc282956849d4af4335af23d0c4e4a
    fetch_asset https://files.pythonhosted.org/packages/15/15/2e7a025fc62d764b151ae6d0f2a92f8081755ebe8d4a64099accc6f77ba6/sentencepiece-0.2.1.tar.gz spm.tgz 8138cec27c2f2282f4a34d9a016e3374cd40e5c6e9cb335063db66a0a3b71fad

    local arch
    case "$(uname -m)" in arm64) arch=arm64;; x86_64) arch=x64;; *) return 1;; esac
    local libdir="$deps/runtimes/osx-$arch/native"
    unzip -oq "$deps/ort.zip" 'build/native/include/*' "runtimes/osx-$arch/native/*" LICENSE ThirdPartyNotices.txt -d "$deps"
    local spm="$deps/sentencepiece-0.2.1/sentencepiece"
    if [[ ! -f "$spm/CMakeLists.txt" ]]; then tar -xzf "$deps/spm.tgz" -C "$deps"; fi
    if [[ ! -f "$deps/spm-build/src/libsentencepiece.a" ]]; then
        cmake -S "$spm" -B "$deps/spm-build" -DCMAKE_BUILD_TYPE=Release -DSPM_ENABLE_SHARED=OFF -DSPM_ENABLE_TCMALLOC=OFF -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 -DCMAKE_POLICY_VERSION_MINIMUM=3.5
        cmake --build "$deps/spm-build" --target sentencepiece-static -j 4
    fi
    xcrun clang++ -std=c++17 -O2 -mmacosx-version-min=14.0 -I"$deps/build/native/include" -I"$spm/src" -c Native/Encoder.cpp -o "$native_stage/Encoder.o"
    runtime_name=libonnxruntime.1.23.2.dylib
    runtime_path="$libdir/libonnxruntime.dylib"
    encoder_flags=(-Xcc -DACCELERATE_NEW_LAPACK -import-objc-header Native/Encoder.h "$native_stage/Encoder.o" "$deps/spm-build/src/libsentencepiece.a" "$runtime_path" -lc++ -Xlinker -rpath -Xlinker @executable_path/../Frameworks)
}

fetch_asset() {
    local url="$1" file="$deps/$2" expected="$3"
    if [[ -f "$file" && "$(shasum -a 256 "$file" | cut -d' ' -f1)" == "$expected" ]]; then return; fi
    local partial
    partial="$(mktemp "$deps/download.XXXXXX")"
    if curl -fLsS --retry 3 "$url" -o "$partial" && [[ "$(shasum -a 256 "$partial" | cut -d' ' -f1)" == "$expected" ]]; then
        mv "$partial" "$file"
    else
        rm -f "$partial"
        echo "Could not verify $2" >&2
        return 1
    fi
}
