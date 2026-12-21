#!/bin/bash
# Build the private, relocatable KinoVSR backend used by BasicVSR++.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
destination="${1:?Usage: build-basicvsr.sh DESTINATION}"
stage="$(mktemp -d "$root/build/.basicvsr.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT

fetch() {
    local name="$1" url="$2" digest="$3"
    if [[ -n "${REFRACT_BASICVSR_ARTIFACTS:-}" ]]; then
        cp "$REFRACT_BASICVSR_ARTIFACTS/$name" "$stage/$name"
    else
        /usr/bin/curl -fsSL --retry 3 "$url" -o "$stage/$name"
    fi
    (cd "$stage" && printf '%s  %s\n' "$digest" "$name" | /usr/bin/shasum -a 256 -c -)
}

python_build=20261215
archive="cpython-3.15.3+$python_build-aarch64-apple-darwin-install_only_stripped.tar.gz"
fetch "$archive" "https://github.com/astral-sh/python-build-standalone/releases/download/$python_build/$archive" \
    84b278fa787bc1df60ca98b94e717170ac663718e63e0babaa5777d152578646
COPYFILE_DISABLE=1 /usr/bin/tar -xzf "$stage/$archive" -C "$stage"
runtime="$stage/python"
python="$runtime/bin/python3.15"
site="$runtime/lib/python3.15/site-packages"
wheels=()
if [[ -n "${REFRACT_BASICVSR_ARTIFACTS:-}" ]]; then
    wheels=(--no-index --find-links "$REFRACT_BASICVSR_ARTIFACTS/wheels")
else
    wheels=(--index-url https://pypi.org/simple)
fi
"$python" -I -B -m pip --isolated --disable-pip-version-check install --no-deps --no-compile \
    --only-binary :all: --require-hashes "${wheels[@]}" -r scripts/basicvsr-requirements.lock
"$python" -I -B -m pip --isolated --disable-pip-version-check check

kino=c081ce572fd301fb628d830f4ac6984c3a424d84
fetch kinovsr-c081ce5.tar.gz "https://codeload.github.com/dmlsrc/KinoVSR/tar.gz/$kino" \
    7eb0b1e918a6e9abc22a507dbab909a3d231c26efec9e32afc35bb7b67f9bc77
COPYFILE_DISABLE=1 /usr/bin/tar -xzf "$stage/kinovsr-c081ce5.tar.gz" -C "$stage"
/usr/bin/rsync -a --exclude '*.safetensors' "$stage/KinoVSR-$kino/kinovsr/" "$site/kinovsr/"
cp "$stage/KinoVSR-$kino/LICENSE" "$runtime/KinoVSR-LICENSE"
printf '%s\n' "$kino" > "$runtime/KinoVSR-revision.txt"

fetch BasicVSR-LICENSE "https://raw.githubusercontent.com/open-mmlab/mmagic/main/LICENSE" \
    3e64e24e7b0ca36054e691b692477232b2ea4c40b1fcd1c567a061bcece1a074
cp "$stage/BasicVSR-LICENSE" "$runtime/BasicVSR-LICENSE"
fetch basicvsrpp-track1.pth \
    https://download.openmmlab.com/mmediting/restorers/basicvsr_plusplus/basicvsr_plusplus_c128n25_ntire_decompress_track1_20210223-7b2eba02.pth \
    7b2eba02a24989bfbf8b2ed4a06c8e6fd5dbeb193b1178ef7171cd1c455ddb0f
/usr/bin/sandbox-exec -p '(version 1) (allow default) (deny network*)' "$python" -I -B \
    -c 'from kinovsr.cli.main import main; raise SystemExit(main())' weights convert \
    "$stage/basicvsrpp-track1.pth" -o "$runtime/basicvsrpp-track1.safetensors" --strip-prefix generator.
(cd "$runtime" && printf '%s\n' '51d323af421a817acf21d46b84cd9dfef29b31e73c55b0007c2d917563c1a63c  basicvsrpp-track1.safetensors' \
    | /usr/bin/shasum -a 256 -c -)

# Launch the relocated interpreter directly. Generated entrypoints embed the staging path.
find "$runtime/bin" -maxdepth 1 \( -type f -o -type l \) ! -name python3.15 ! -name python3 ! -name python -delete
find "$runtime" -type d -name __pycache__ -prune -exec rm -rf {} +
/usr/bin/python3 -I -B -S scripts/runtime-audit.py "$runtime"
mv "$runtime" "$destination"
