#!/bin/bash
set -euo pipefail

project=$(cd "$(dirname "$0")" && pwd)
cache="$1"
bundle="$2"
openswx_revision=cc4f21d8309119cdb23924c995df137b75ddf453
pugi_revision=ee86beb30e4973f5feffe3ce63bfa4fbadf72f38
cadmpeg_version=0.7.15
mkdir -p "$cache"

fetch() {
    local url="$1" output="$2" digest="$3"
    if [[ ! -f "$output" ]]; then
        curl -fLsS --retry 2 "$url" -o "$output.part"
        printf '%s  %s\n' "$digest" "$output.part" | shasum -a 256 -c
        mv "$output.part" "$output"
    fi
    printf '%s  %s\n' "$digest" "$output" | shasum -a 256 -c
}

if command -v cmake >/dev/null; then
    cmake_tool=(cmake)
else
    cmake_tool=(uvx --from cmake==4.5.1 cmake)
fi

fetch "https://codeload.github.com/schwitters/openswx/tar.gz/$openswx_revision" \
    "$cache/openswx.tar.gz" 6355ac242bd8a5ce62b5a41039f5104e634b15bc2fa6862fb6b7993ff71e9545
fetch "https://codeload.github.com/zeux/pugixml/tar.gz/$pugi_revision" \
    "$cache/pugixml.tar.gz" 51c102d4187fac99daa38af281b0772c5e6c586f65004cdc63f8f2e011a21492
fetch "https://raw.githubusercontent.com/cadmpeg/cadmpeg/v$cadmpeg_version/LICENSE" \
    "$cache/cadmpeg-license.txt" db7332814a00615b025608278dc1cc53148209baaa4d71073e5f67cac82f979e
openswx="$cache/openswx-$openswx_revision"
pugi="$cache/pugixml-$pugi_revision"
[[ -d "$openswx" ]] || tar -xzf "$cache/openswx.tar.gz" -C "$cache"
[[ -d "$pugi" ]] || tar -xzf "$cache/pugixml.tar.gz" -C "$cache"

if [[ ! -f "$cache/pugi-install/lib/libpugixml.a" ]]; then
    "${cmake_tool[@]}" -S "$pugi" -B "$cache/pugi-build" -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0 -DCMAKE_INSTALL_PREFIX="$cache/pugi-install" -DBUILD_SHARED_LIBS=OFF
    "${cmake_tool[@]}" --build "$cache/pugi-build" --parallel 4
    "${cmake_tool[@]}" --install "$cache/pugi-build"
fi
if [[ ! -f "$cache/swx-build/libopenswx.a" ]]; then
    "${cmake_tool[@]}" -S "$openswx/libopenswx" -B "$cache/swx-build" \
        -DBUILD_TESTING=OFF -DOPENPARASOLID_BUILD_TOOLS=OFF -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0 -DCMAKE_PREFIX_PATH="$cache/pugi-install"
    "${cmake_tool[@]}" --build "$cache/swx-build" --parallel 6
fi
if [[ ! -x "$cache/cadmpeg-$cadmpeg_version/bin/cadmpeg" ]]; then
    CARGO_TARGET_DIR="$cache/cargo-target" MACOSX_DEPLOYMENT_TARGET=26.0 \
        cargo install cadmpeg --version "=$cadmpeg_version" --locked --no-default-features \
        --features sldprt,step --root "$cache/cadmpeg-$cadmpeg_version"
fi

xcrun clang++ -std=c++20 -O2 -mmacosx-version-min=26.0 \
    -I"$openswx/libopenswx/include" -I"$cache/swx-build/generated_include" -I"$cache/pugi-install/include" \
    "$project/Sources/SolidWorksDrawing.cpp" "$cache/swx-build/libopenswx.a" \
    "$cache/swx-build/openparasolid-build/libopenparasolid.a" "$cache/pugi-install/lib/libpugixml.a" -lz \
    -o "$bundle/Helpers/swdrawing"
cp "$cache/cadmpeg-$cadmpeg_version/bin/cadmpeg" "$bundle/Helpers/"
xcrun strip -x "$bundle/Helpers/cadmpeg"
cp "$openswx/LICENSE" "$bundle/Resources/Licenses/OpenSWX-LICENSE"
cp "$pugi/LICENSE.md" "$bundle/Resources/Licenses/PugiXML-LICENSE"
cp "$cache/cadmpeg-license.txt" "$bundle/Resources/Licenses/CADmpeg-LICENSE"
codesign --force --sign - "$bundle/Helpers/cadmpeg"
codesign --force --sign - "$bundle/Helpers/swdrawing"
