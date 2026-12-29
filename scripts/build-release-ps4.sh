#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
OUT_DIR="$ROOT/build/ps4"
VERSION=$(tr -d '[:space:]' < "$ROOT/VERSION")
APP_VER=$VERSION
TITLE="TikCast PS4"
TITLE_ID="TKCT00001"
CONTENT_ID="IV0000-TKCT00001_00-TIKCASTPS4000000"
GOOGLE_ID="${ORBISCAST_GOOGLE_CLIENT_ID:-}"
GOOGLE_SECRET="${ORBISCAST_GOOGLE_CLIENT_SECRET:-}"

if [[ ! "$VERSION" =~ ^[0-9]{2}\.[0-9]{2}$ ]]; then
  echo "VERSION must be numeric XX.YY; got '$VERSION'" >&2
  exit 1
fi

mkdir -p "$OUT_DIR"
TMP_STAGE=$(mktemp -d)
trap 'rm -rf "$TMP_STAGE"' EXIT
export ORBISCAST_GOOGLE_CLIENT_ID="$GOOGLE_ID"
export ORBISCAST_GOOGLE_CLIENT_SECRET="$GOOGLE_SECRET"
python3 "$ROOT/scripts/embed-web.py" "$TMP_STAGE/generated"

WORK_DIR="/tmp/tikcast-ps4-build"
rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR"
cp -a "$ROOT/src" "$ROOT/plugin" "$ROOT/launcher" "$ROOT/assets" "$ROOT/third_party" "$ROOT/scripts" "$TMP_STAGE/generated" "$WORK_DIR/"

docker run --rm -v "$WORK_DIR:/work" \
  -e PS4_PAYLOAD_SDK=/opt/ps4-payload-sdk/ps4-payload-sdk \
  -e OO_PS4_TOOLCHAIN=/opt/OpenOrbis-PS4-Toolchain/OpenOrbis/PS4Toolchain \
  -e GOLDHEN_SDK=/opt/GoldHEN_Plugins_SDK \
  -e DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1 \
  tikcast-ps4-builder:latest bash -c "
    set -euo pipefail
    mkdir -p /work/out /work/stage/sce_sys/about /work/stage/sce_module

    echo '=== [1/3] Building orbiscast-daemon.elf (PS4) ==='
    AR_BIN=\$(command -v llvm-ar || command -v ar)
    CC=\"\$PS4_PAYLOAD_SDK/bin/orbis-clang\" AR=\"\$AR_BIN\" BEARSSL_DIR=/work/third_party/bearssl \
      bash /work/scripts/build-bearssl.sh /work/out/libbearssl-ps4.a /work/out/bearssl-ps4-obj
    VO_AACENC_LIB=/opt/vo-aacenc/lib/libvo-aacenc.a BEARSSL_LIB=/work/out/libbearssl-ps4.a \
      ORBISCAST_VERSION=$VERSION bash /work/scripts/build-ps4.sh /work/generated/include /work/out/orbiscast-daemon.elf
    OBJDUMP=\$(command -v llvm-objdump || command -v objdump || echo \$PS4_PAYLOAD_SDK/bin/llvm-objdump)
    \$OBJDUMP -d --disassemble-symbols=__kernel_init /work/out/orbiscast-daemon.elf > /tmp/kinit.dis
    for fw in 0x13520000 0x14000000 0x14020000 0x14040000; do
      grep -qi \"\$fw\" /tmp/kinit.dis || { echo \"ERROR: PS4_PAYLOAD_SDK missing \$fw in __kernel_init\" >&2; exit 1; }
    done
    rm -f /tmp/kinit.dis

    echo '=== [2/3] Building orbiscast_audio_tap.prx (PS4 GoldHEN Plugin) ==='
    TC=\$OO_PS4_TOOLCHAIN
    GH=\$GOLDHEN_SDK
    clang -D__FINAL__=1 --target=x86_64-pc-freebsd12-elf -fPIC -funwind-tables -Wall -Wextra \
      -D__USE_PRINTF__ -D_BSD_SOURCE=1 -D__BSD_VISIBLE=1 -D__PS4__=1 -DOO=1 -D__OPENORBIS__=1 \
      -isysroot \$TC -isystem \$TC/include -I\$GH/include -I/work/src/audio \
      -c /work/plugin/orbiscast_audio_tap.c -o /work/out/audio_tap.o
    ld.lld -m elf_x86_64 -pie -e _init --script \$TC/link.x --eh-frame-hdr \
      -L\$TC/lib -L\$GH \
      \$GH/build/crtprx.o /work/out/audio_tap.o \
      -lSceLibcInternal -lGoldHEN_Hook -lkernel -lSceSysmodule \
      -o /work/out/audio_tap.elf
    \$TC/bin/linux/create-fself -in /work/out/audio_tap.elf --out /work/out/audio_tap.oelf --lib /work/out/orbiscast_audio_tap.prx --paid 0x3800000000000011

    echo '=== [3/3] Building TikCast PS4 .pkg ==='
    clang --target=x86_64-pc-freebsd12-elf -fPIC -funwind-tables -O2 -Wall -Wextra \
      -DORBISCAST_VERSION='\"$VERSION\"' \
      -DORBISCAST_GOOGLE_CLIENT_ID='\"$GOOGLE_ID\"' \
      -DORBISCAST_GOOGLE_CLIENT_SECRET='\"$GOOGLE_SECRET\"' \
      -isysroot \$TC -isystem \$TC/include \
      -c /work/launcher/main.c -o /work/out/launcher.o
    ld.lld -m elf_x86_64 -pie --script \$TC/link.x --eh-frame-hdr \
      -L\$TC/lib /work/out/launcher.o \$TC/lib/crt1.o \
      -lc -lm -lkernel -lSceNet -lSceHttp -lSceSsl -lSceImeDialog -lScePad -lSceUserService -lSceSystemService -lSceSysmodule -lSceCommonDialog -lSceWebBrowserDialog -lSceMsgDialog -lSceVideoOut \
      -o /work/out/launcher.elf
    \$TC/bin/linux/create-fself -in /work/out/launcher.elf --out /work/out/launcher.oelf --eboot /work/stage/eboot.bin --paid 0x3800000000000011

    PKGT=\$TC/bin/linux/PkgTool.Core
    \$PKGT sfo_new /work/stage/sce_sys/param.sfo
    \$PKGT sfo_setentry /work/stage/sce_sys/param.sfo APP_TYPE --type Integer --maxsize 4 --value 1
    \$PKGT sfo_setentry /work/stage/sce_sys/param.sfo APP_VER --type Utf8 --maxsize 8 --value $APP_VER
    \$PKGT sfo_setentry /work/stage/sce_sys/param.sfo ATTRIBUTE --type Integer --maxsize 4 --value 0
    \$PKGT sfo_setentry /work/stage/sce_sys/param.sfo CATEGORY --type Utf8 --maxsize 4 --value gd
    \$PKGT sfo_setentry /work/stage/sce_sys/param.sfo CONTENT_ID --type Utf8 --maxsize 48 --value $CONTENT_ID
    \$PKGT sfo_setentry /work/stage/sce_sys/param.sfo DOWNLOAD_DATA_SIZE --type Integer --maxsize 4 --value 0
    \$PKGT sfo_setentry /work/stage/sce_sys/param.sfo SYSTEM_VER --type Integer --maxsize 4 --value 0
    \$PKGT sfo_setentry /work/stage/sce_sys/param.sfo TITLE --type Utf8 --maxsize 128 --value \"$TITLE\"
    \$PKGT sfo_setentry /work/stage/sce_sys/param.sfo TITLE_ID --type Utf8 --maxsize 12 --value $TITLE_ID
    \$PKGT sfo_setentry /work/stage/sce_sys/param.sfo VERSION --type Utf8 --maxsize 8 --value $APP_VER

    cp /work/assets/icon0.png /work/stage/sce_sys/icon0.png
    cp /work/assets/pic1.png /work/stage/sce_sys/pic1.png
    cp \$TC/src/modules/libc.prx /work/stage/sce_module/libc.prx
    cp \$TC/src/modules/libSceFios2.prx /work/stage/sce_module/libSceFios2.prx
    cp \$TC/samples/dialogs/sce_sys/about/right.sprx /work/stage/sce_sys/about/right.sprx
    cp /work/assets/fonts/inter-regular.ttf /work/stage/oc_font_reg.ttf
    cp /work/assets/fonts/inter-semibold.ttf /work/stage/oc_font_sb.ttf
    cp /work/generated/pages/index.html /work/stage/oc_index.html
    cp /work/generated/pages/app.html /work/stage/oc_app.html
    cp /work/generated/pages/overlay.html /work/stage/oc_overlay.html
    cp /work/generated/pages/oauth.js /work/stage/oc_oauth.js
    cp /work/out/orbiscast-daemon.elf /work/stage/orbiscast-daemon.elf
    cp /work/out/orbiscast_audio_tap.prx /work/stage/orbiscast_audio_tap.prx

    \$TC/bin/linux/create-gp4 -out /work/stage/pkg.gp4 --content-id=$CONTENT_ID \
      --files 'eboot.bin sce_sys/param.sfo sce_sys/icon0.png sce_sys/pic1.png sce_sys/about/right.sprx sce_module/libc.prx sce_module/libSceFios2.prx orbiscast-daemon.elf orbiscast_audio_tap.prx oc_font_reg.ttf oc_font_sb.ttf oc_index.html oc_app.html oc_overlay.html oc_oauth.js'
    (cd /work/stage && \$PKGT pkg_build /work/stage/pkg.gp4 /work/out)
    mv /work/out/$CONTENT_ID.pkg /work/out/TikCast-PS4-v$VERSION.pkg
    \$PKGT pkg_validate /work/out/TikCast-PS4-v$VERSION.pkg
    ls -lh /work/out/orbiscast-daemon.elf /work/out/orbiscast_audio_tap.prx /work/out/TikCast-PS4-v$VERSION.pkg
  "

cp "$WORK_DIR/out/orbiscast-daemon.elf" "$OUT_DIR/"
cp "$WORK_DIR/out/orbiscast_audio_tap.prx" "$OUT_DIR/"
cp "$WORK_DIR/out/TikCast-PS4-v$VERSION.pkg" "$OUT_DIR/"
cp "$OUT_DIR/TikCast-PS4-v$VERSION.pkg" "$OUT_DIR/TikCast-PS4.pkg"
(cd "$OUT_DIR" && sha256sum orbiscast-daemon.elf orbiscast_audio_tap.prx "TikCast-PS4-v$VERSION.pkg" TikCast-PS4.pkg > SHA256SUMS.txt)
docker run --rm -v "$WORK_DIR:/work" tikcast-ps4-builder:latest bash -c 'rm -rf /work/out /work/stage'
rm -rf "$WORK_DIR"
cat "$OUT_DIR/SHA256SUMS.txt"
