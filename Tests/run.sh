#!/bin/bash
set -euo pipefail
project=$(cd "$(dirname "$0")/.." && pwd)
cd "$project"

build_dir=${STEPVIEW_BUILD_DIR:-"$project/build"}
deps_dir=${STEPVIEW_DEPS_DIR:-"$build_dir/deps"}
mkdir -p "$build_dir"
testing=$(mktemp -d "$build_dir/measurement-tests.XXXXXX")
trap 'rm -rf "$testing"' EXIT
app="$testing/3Dview.app"
./build.sh "$app"
frameworks="$app/Contents/Frameworks"
occt="$deps_dir/opencascade/7.9.3_1"
links=()
for lib in TKDESTEP TKDEIGES TKXSBase TKDEGLTF TKDEOBJ TKDESTL TKXCAF TKRWMesh TKMesh TKBRep TKTopAlgo TKG3d TKMath TKLCAF TKernel TKPrim; do
    dylib="$frameworks/lib$lib.7.9.dylib"
    if [[ ! -e "$dylib" ]]; then
        dylib="$occt/lib/lib$lib.7.9.dylib"
    fi
    links+=("$dylib")
done
xcrun clang++ -std=c++17 -O2 -mmacosx-version-min=26.0 -isystem "$occt/include/opencascade" \
    -c Sources/STEPImport.cpp -o "$testing/STEPImport.o"
xcrun clang++ -std=c++17 -O2 -mmacosx-version-min=26.0 \
    -c Sources/PLYImport.cpp -o "$testing/PLYImport.o"
xcrun clang++ -std=c++17 -O2 -mmacosx-version-min=26.0 -isystem "$occt/include/opencascade" \
    Tests/MeasurementFixture.cpp "${links[@]}" -Wl,-rpath,"$frameworks" -o "$testing/make-fixture"
"$testing/make-fixture" "$testing/fixture.step"
cat > "$testing/fixture.obj" <<'OBJ'
v 0 0 0
v 10 0 0
v 0 10 0
v 0 0 10
f 1 3 2
f 1 2 4
f 1 4 3
f 2 3 4
OBJ

/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier local.stepview.viewer.measurement-tests' "$app/Contents/Info.plist"
xcrun swiftc -swift-version 6 -target arm64-apple-macosx26.0 -O \
    -import-objc-header Sources/STEPImport.h \
    Tests/MeasurementChecks.swift Sources/Models.swift Sources/Viewport.swift Sources/DWGImport.swift Sources/SolidWorksImport.swift \
    "$testing/STEPImport.o" "$testing/PLYImport.o" "${links[@]}" -lc++ -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    -o "$app/Contents/MacOS/3Dview"
codesign --force --sign - "$app"
"$app/Contents/MacOS/3Dview" "$testing/fixture.step" "$testing/fixture.obj" "$@"
