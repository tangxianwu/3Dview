#!/bin/bash
set -euo pipefail

project=$(cd "$(dirname "$0")" && pwd)
cache="$1/opensw-view"
bundle="$2"
revision=922fc988f98a20496a82b4551c307fbea54fe3ef
mkdir -p "$cache"

fetch() {
    local url="$1" file="$2" digest="$3"
    if [[ ! -f "$file" ]]; then
        curl -fLsS --retry 2 "$url" -o "$file.part"
        printf '%s  %s\n' "$digest" "$file.part" | shasum -a 256 -c
        mv "$file.part" "$file"
    fi
    printf '%s  %s\n' "$digest" "$file" | shasum -a 256 -c
}

fetch "https://codeload.github.com/cehaho/OpenSW/tar.gz/$revision" \
    "$cache/OpenSW.tar.gz" 18199b7b7ffabeb50f756c1cd38d4840f76d645475f2e8e927010cd08268cf32
fetch "https://files.pythonhosted.org/packages/69/1b/077b508e3e500e1629d366249c3ccb32f95e50258b231705c09e3c7a4366/olefile-0.47.zip" \
    "$cache/olefile-0.47.zip" 599383381a0bf3dfbd932ca0ca6515acd174ed48870cbf7fee123d698c192c1c
fetch "https://raw.githubusercontent.com/python/cpython/v3.12.16/LICENSE" \
    "$cache/CPython-LICENSE.txt" 3b2f81fe21d181c499c59a256c8e1968455d6689d269aa85373bfb6af41da3bf
upstream="$cache/OpenSW-$revision"
[[ -d "$upstream/src/sldprt" ]] || tar -xzf "$cache/OpenSW.tar.gz" -C "$cache"
patched="$cache/patched-$revision"
[[ -d "$patched/sldprt" ]] || cp -R "$upstream/src" "$patched"
patch_module() {
    local module="$1" source_patch="$2"
    patch -s -o "$cache/$module.py.part" "$upstream/src/sldprt/$module.py" "$project/Tools/$source_patch"
    if cmp -s "$cache/$module.py.part" "$patched/sldprt/$module.py"; then
        unlink "$cache/$module.py.part"
    else
        mv "$cache/$module.py.part" "$patched/sldprt/$module.py"
    fi
}
patch_module drawing opensw-zh-views.patch
patch_module assembly opensw-assembly-paths.patch

if [[ ! -x "$cache/venv/bin/python" ]]; then
    uv venv --python 3.12.16 "$cache/venv"
fi
uv pip install --python "$cache/venv/bin/python" "$cache/olefile-0.47.zip" \
    PyInstaller==6.19.0 pyinstaller-hooks-contrib==2026.11
"$cache/venv/bin/python" -m PyInstaller --noconfirm --onefile --target-arch arm64 \
    --name opensw-view --paths "$patched" --distpath "$bundle/Helpers" \
    --workpath "$cache/work" --specpath "$cache" "$project/Tools/opensw_view.py"

# Redistribute the standalone converter with its corresponding sources.
licenses="$bundle/Resources/Licenses"
source="$licenses/OpenSW-source"
mkdir -p "$source/Tools"
cp "$cache/OpenSW.tar.gz" "$cache/olefile-0.47.zip" "$source/"
cp "$project/Tools/opensw_view.py" "$project/Tools"/opensw-*.patch "$source/Tools/"
cp "$project/build-opensw.sh" "$source/"
cp "$upstream/LICENSE" "$licenses/OpenSW-AGPL.txt"
cp "$upstream/NOTICE" "$licenses/OpenSW-NOTICE.txt"
cp "$cache/CPython-LICENSE.txt" "$licenses/"
cp "$cache"/venv/lib/python3.12/site-packages/pyinstaller-*.dist-info/licenses/COPYING.txt \
    "$licenses/PyInstaller-COPYING.txt"
unzip -p "$cache/olefile-0.47.zip" olefile-0.47/LICENSE.txt > "$licenses/olefile-LICENSE.txt"
codesign --verify --strict "$bundle/Helpers/opensw-view"
