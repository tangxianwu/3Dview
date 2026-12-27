#!/bin/bash
set -euo pipefail

project=$(cd "$(dirname "$0")" && pwd)
app_dir=${1:-"$project/build/3Dview.app"}
mkdir -p "$(dirname "$app_dir")"
app_dir="$(cd "$(dirname "$app_dir")" && pwd)/$(basename "$app_dir")"
build_dir=${STEPVIEW_BUILD_DIR:-"$project/build"}
deps_dir=${STEPVIEW_DEPS_DIR:-"$build_dir/deps"}
mkdir -p "$build_dir" "$deps_dir"
build_dir=$(cd "$build_dir" && pwd)
deps_dir=$(cd "$deps_dir" && pwd)

if [[ "$(uname -m)" != arm64 ]]; then
    printf '%s\n' '请在 Apple 芯片的 Mac 上构建。' >&2
    exit 1
fi

fetch_bottle() {
    local name="$1" digest="$2" archive="$deps_dir/$1-$2.tar.gz" token
    [[ -d "$deps_dir/$name" ]] && return
    if [[ ! -f "$archive" ]]; then
        token=$(curl -fLsS "https://ghcr.io/token?service=ghcr.io&scope=repository:homebrew/core/$name:pull" |
            /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])')
        curl -fLsS --retry 2 -H "Authorization: Bearer $token" \
            "https://ghcr.io/v2/homebrew/core/$name/blobs/sha256:$digest" -o "$archive.part"
        mv "$archive.part" "$archive"
    fi
    printf '%s  %s\n' "$digest" "$archive" | shasum -a 256 -c
    tar -xzf "$archive" -C "$deps_dir"
}

fetch_bottle opencascade b62765e91c1b704cbee71297fc1901beb9db38d6a08d720735b490c10684b957
fetch_bottle tbb b42c154310ff3819dd5efcef8a52e6f12547bf52d2299c9e60bf88e4c22b46bd
fetch_bottle freetype 74ee3577ff475f019e379070f89dca205e9d90742fe18623722ea455482a4d05
fetch_bottle libpng 6461c4dde6a693b559c531357b32126bd649ab67f53db5a5b70c25a5c12de4f1
fetch_bottle brotli 7b92f3978056e44ac3f4bb6f5fc1ec31278a6b5972706236e8988e7c255cb3d4
fetch_bottle libredwg 1bd96cc918ad05f71961a904a31dc7b9a48b80bc77d4270777a70d3e7e2ffd4f

staging=$(mktemp -d "$build_dir/stepview.XXXXXX")
trap 'rm -rf "$staging"' EXIT
bundle="$staging/3Dview.app/Contents"
frameworks="$bundle/Frameworks"
mkdir -p "$bundle/MacOS" "$bundle/Helpers" "$bundle/Resources/Licenses" "$frameworks"

occt="$deps_dir/opencascade/7.9.3_1"
cp "$project/Resources/Info.plist" "$bundle/Info.plist"
cp "$project/Resources/Viewport.metal" "$bundle/Resources/"
cp "$project/Resources/AppIcon.icns" "$bundle/Resources/"
cp "$project/Resources/Third-Party.txt" "$bundle/Resources/Licenses/"
cp "$project/Resources/FreeType-LICENSE.txt" "$bundle/Resources/Licenses/"

roots=(TKDESTEP TKDEIGES TKXSBase TKDEGLTF TKDEOBJ TKDESTL TKXCAF TKRWMesh TKMesh TKBRep TKTopAlgo TKG3d TKMath TKLCAF TKernel)
xcrun clang++ -std=c++17 -O2 -mmacosx-version-min=26.0 -isystem "$occt/include/opencascade" \
    -c "$project/Sources/STEPImport.cpp" -o "$staging/STEPImport.o"
xcrun clang++ -std=c++17 -O2 -mmacosx-version-min=26.0 \
    -c "$project/Sources/PLYImport.cpp" -o "$staging/PLYImport.o"
/usr/bin/python3 "$project/bundle-libraries.py" "$deps_dir" "$frameworks" "${roots[@]}"

links=()
for lib in "${roots[@]}"; do
    links+=("$frameworks/lib$lib.7.9.dylib")
done
xcrun swiftc -swift-version 6 -target arm64-apple-macosx26.0 -O \
    -import-objc-header "$project/Sources/STEPImport.h" \
    "$project/Sources/App.swift" "$project/Sources/Models.swift" "$project/Sources/Viewport.swift" \
    "$project/Sources/DWGImport.swift" "$project/Sources/LiquidGlassComponents.swift" \
    "$project/Sources/WorkspaceView.swift" "$project/Sources/SolidWorksImport.swift" \
    "$project/Sources/SolidWorksDrawingView.swift" \
    "$staging/STEPImport.o" "$staging/PLYImport.o" "${links[@]}" \
    -lc++ -Xlinker -rpath -Xlinker @executable_path/../Frameworks -o "$bundle/MacOS/3Dview"

cp "$occt"/share/doc/opencascade/{LICENSE_LGPL_21.txt,OCCT_LGPL_EXCEPTION.txt} "$bundle/Resources/Licenses/"
for spec in 'tbb:LICENSE*' 'freetype:LICENSE*' 'freetype:FTL.TXT' 'libpng:LICENSE*' 'brotli:LICENSE*'; do
    name=${spec%:*}
    pattern=${spec#*:}
    while IFS= read -r file; do
        cp "$file" "$bundle/Resources/Licenses/$name-$(basename "$file")"
    done < <(find "$deps_dir/$name" -type f -iname "$pattern")
done

libredwg="$deps_dir/libredwg/0.15"
cp "$libredwg/bin/dwgread" "$bundle/Helpers/"
cp "$libredwg/lib/libredwg.0.dylib" "$frameworks/"
chmod u+w "$bundle/Helpers/dwgread" "$frameworks/libredwg.0.dylib"
install_name_tool -id @loader_path/libredwg.0.dylib "$frameworks/libredwg.0.dylib"
install_name_tool -change '@@HOMEBREW_CELLAR@@/libredwg/0.15/lib/libredwg.0.dylib' \
    @loader_path/../Frameworks/libredwg.0.dylib "$bundle/Helpers/dwgread"
codesign --force --sign - "$frameworks/libredwg.0.dylib"
codesign --force --sign - "$bundle/Helpers/dwgread"
cp "$libredwg/COPYING" "$bundle/Resources/Licenses/LibreDWG-COPYING"

bash "$project/build-solidworks.sh" "$deps_dir/solidworks" "$bundle"
xcrun clang++ -std=c++17 -O2 -mmacosx-version-min=26.0 -isystem "$occt/include/opencascade" \
    "$project/Tools/STEPToSTL.cpp" "${links[@]}" -Wl,-rpath,@executable_path/../Frameworks \
    -o "$bundle/Helpers/step-to-stl"
codesign --force --sign - "$bundle/Helpers/step-to-stl"
bash "$project/build-opensw.sh" "$deps_dir/solidworks" "$bundle"

codesign --force --sign - "$staging/3Dview.app"
codesign --verify --deep --strict "$staging/3Dview.app"
if [[ -e "$app_dir" ]]; then
    [[ -f "$app_dir/Contents/MacOS/3Dview" ]] || { printf '目标已存在：%s\n' "$app_dir" >&2; exit 1; }
    rm -rf "$app_dir"
fi
mv "$staging/3Dview.app" "$app_dir"
printf '%s\n' "$app_dir"
