#!/usr/bin/env bash
set -Eeuo pipefail

BASE_IMAGE_URL="https://downloads.raspberrypi.com/raspios_lite_arm64/images/raspios_lite_arm64-2025-10-02/2025-10-01-raspios-trixie-arm64-lite.img.xz"
MINIMUM_FREE_MB=2000
ROOT_PARTITION=2
PV_VERSION="latest"
FORCE=0

usage() {
    cat <<'EOF'
Build the Limelight image locally from this checkout, including uncommitted changes.

Usage: bash build-limelight-local.sh [--version VERSION] [--force] [OUTPUT.img]

Defaults:
  VERSION   latest PhotonVision release
  OUTPUT    ~/photonvision-build/photonvision_limelight.img
EOF
}

OUTPUT="${HOME}/photonvision-build/photonvision_limelight.img"
OUTPUT_SPECIFIED=0
ORIGINAL_ARGS=("$@")
while (($#)); do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --version)
            (($# >= 2)) || { echo "Missing value for --version" >&2; exit 2; }
            PV_VERSION="$2"
            shift 2
            ;;
        --force)
            FORCE=1
            shift
            ;;
        -*)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
        *)
            OUTPUT="$1"
            OUTPUT_SPECIFIED=1
            shift
            ;;
    esac
done

if [[ "$OUTPUT" != /* ]]; then
    OUTPUT="$PWD/$OUTPUT"
fi

OUTPUT_DIR="$(dirname "$OUTPUT")"
if [[ -e "$OUTPUT" && "$FORCE" -ne 1 ]]; then
    echo "Output already exists: $OUTPUT (use --force to replace it)" >&2
    exit 1
fi
mkdir -p "$OUTPUT_DIR"

if [[ "$EUID" -ne 0 ]]; then
    if [[ "$OUTPUT_SPECIFIED" -eq 0 ]]; then
        ORIGINAL_ARGS+=("$OUTPUT")
    fi
    if [[ -n "${GH_TOKEN:-}" ]]; then
        exec sudo --preserve-env=GH_TOKEN bash "$0" "${ORIGINAL_ARGS[@]}"
    fi
    exec sudo bash "$0" "${ORIGINAL_ARGS[@]}"
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -e "$OUTPUT" && "$FORCE" -ne 1 ]]; then
    echo "Output already exists: $OUTPUT (use --force to replace it)" >&2
    exit 1
fi

required_commands=(
    awk chroot cp curl dd df e2fsck grep losetup mount mktemp parted
    python3 resize2fs sleep tail tar tr umount xz
)
for command_name in "${required_commands[@]}"; do
    if ! command -v "$command_name" >/dev/null 2>&1; then
        echo "Missing required command: $command_name" >&2
        echo "On Debian/Ubuntu, install: sudo apt install curl e2fsprogs parted python3 util-linux xz-utils" >&2
        exit 1
    fi
done

HOST_ARCH="$(uname -m)"
if [[ "$HOST_ARCH" != "aarch64" && "$HOST_ARCH" != "arm64" ]]; then
    QEMU_AARCH64="/usr/bin/qemu-aarch64-static"
    if [[ ! -x "$QEMU_AARCH64" ]]; then
        echo "Cross-building this ARM64 image requires qemu-aarch64-static." >&2
        echo "On Debian/Ubuntu, install: sudo apt install qemu-user-static binfmt-support" >&2
        exit 1
    fi

    if [[ ! -e /proc/sys/fs/binfmt_misc/status ]]; then
        mount -t binfmt_misc binfmt_misc /proc/sys/fs/binfmt_misc 2>/dev/null || true
    fi
    BINFMT_ENTRY="/proc/sys/fs/binfmt_misc/qemu-aarch64"
    if [[ ! -e "$BINFMT_ENTRY" ]] && command -v update-binfmts >/dev/null 2>&1; then
        update-binfmts --enable qemu-aarch64 || true
    fi
    if [[ ! -e "$BINFMT_ENTRY" ]] || ! grep -q '^enabled' "$BINFMT_ENTRY"; then
        echo "The qemu-aarch64 binfmt handler is not enabled." >&2
        echo "Install binfmt-support and enable qemu-aarch64 before building." >&2
        exit 1
    fi
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/photonvision-limelight.XXXXXX")"
IMAGE="$WORK_DIR/raspios.img"
ROOTFS="$WORK_DIR/rootfs"
LOOPDEV=""
ROOTDEV=""
RESOLV_SAVED=0

cleanup() {
    status=$?
    set +e
    if [[ -n "$ROOTFS" && -d "$ROOTFS" ]]; then
        if [[ "$RESOLV_SAVED" -eq 1 && -e "$WORK_DIR/resolv.conf.original" ]]; then
            mv "$WORK_DIR/resolv.conf.original" "$ROOTFS/etc/resolv.conf"
        fi
        umount --recursive "$ROOTFS" 2>/dev/null
    fi
    if [[ -n "$LOOPDEV" ]]; then
        losetup --detach "$LOOPDEV" 2>/dev/null
    fi
    if [[ -n "$WORK_DIR" && "$WORK_DIR" == "${TMPDIR:-/tmp}"/photonvision-limelight.* ]]; then
        rm -rf -- "$WORK_DIR"
    fi
    exit "$status"
}
trap cleanup EXIT

echo "Downloading Raspberry Pi OS base image..."
curl --fail --location --retry 3 "$BASE_IMAGE_URL" | xz --decompress --stdout > "$IMAGE"

LOOPDEV="$(losetup --find --show --partscan "$IMAGE")"
ROOTDEV="${LOOPDEV}p${ROOT_PARTITION}"
for _ in {1..20}; do
    [[ -b "$ROOTDEV" ]] && break
    sleep 1
done
if [[ ! -b "$ROOTDEV" ]]; then
    echo "Root partition was not found: $ROOTDEV" >&2
    exit 1
fi

mkdir -p "$ROOTFS"
mount "$ROOTDEV" "$ROOTFS"
available_mb="$(df --block-size=1M --output=avail "$ROOTFS" | tail -n 1 | tr -d ' ')"
umount "$ROOTFS"
extra_mb=$((MINIMUM_FREE_MB - available_mb))
if ((extra_mb > 0)); then
    echo "Expanding image by ${extra_mb} MiB for the build..."
    dd if=/dev/zero bs=1M count="$extra_mb" status=progress >> "$IMAGE"
    losetup --set-capacity "$LOOPDEV"
    parted --script "$LOOPDEV" resizepart "$ROOT_PARTITION" 100%
    e2fsck -p -f "$ROOTDEV"
    resize2fs "$ROOTDEV"
fi

mount "$ROOTDEV" "$ROOTFS"
mkdir -p "$ROOTFS/proc" "$ROOTFS/sys" "$ROOTFS/dev" "$ROOTFS/run"
mount -t proc proc "$ROOTFS/proc"
mount -t sysfs sysfs "$ROOTFS/sys"
mount -t tmpfs tmpfs "$ROOTFS/run"
mount --rbind /dev "$ROOTFS/dev"

if [[ "$HOST_ARCH" != "aarch64" && "$HOST_ARCH" != "arm64" ]]; then
    cp "$QEMU_AARCH64" "$ROOTFS/usr/bin/qemu-aarch64-static"
fi

if [[ -e "$ROOTFS/etc/resolv.conf" || -L "$ROOTFS/etc/resolv.conf" ]]; then
    mv "$ROOTFS/etc/resolv.conf" "$WORK_DIR/resolv.conf.original"
    RESOLV_SAVED=1
fi
cp /etc/resolv.conf "$ROOTFS/etc/resolv.conf"

mkdir -p "$ROOTFS/tmp/build"
tar -C "$REPO_ROOT" --exclude=.git --exclude=build-local -cf - . | tar -C "$ROOTFS/tmp/build" -xf -
build_date="$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
commit_sha="$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null || echo local)"
commit_tag="$(git -C "$REPO_ROOT" describe --tags --abbrev=0 2>/dev/null || echo untagged)"
python3 - "$build_date" "$commit_sha" "$commit_tag" "$BASE_IMAGE_URL" > "$ROOTFS/tmp/build/image-metadata.json" <<'PY'
import json
import sys

build_date, commit_sha, commit_tag, image_source = sys.argv[1:]
print(json.dumps({
    "build_date": build_date,
    "commit_sha": commit_sha,
    "commit_tag": commit_tag,
    "image_name": "limelight",
    "image_source": image_source,
}))
PY

echo "Installing PhotonVision and Limelight configuration in the image..."
chroot "$ROOTFS" /usr/bin/env \
    "GH_TOKEN=${GH_TOKEN:-}" \
    "loopdev=$LOOPDEV" \
    "PV_VERSION=$PV_VERSION" \
    /bin/bash -c '
        set -e
        cd /tmp/build
        chmod +x ./install_limelight.sh ./install_common.sh
        ./install_limelight.sh "$PV_VERSION"
        ./install_common.sh
    '

if [[ "$RESOLV_SAVED" -eq 1 ]]; then
    mv "$WORK_DIR/resolv.conf.original" "$ROOTFS/etc/resolv.conf"
    RESOLV_SAVED=0
fi
umount --recursive "$ROOTFS"
losetup --detach "$LOOPDEV"
LOOPDEV=""

mv -f "$IMAGE" "$OUTPUT"
if [[ -n "${SUDO_UID:-}" && -n "${SUDO_GID:-}" ]]; then
    chown "$SUDO_UID:$SUDO_GID" "$OUTPUT"
fi
echo "Image built: $OUTPUT"
echo "This is an uncompressed, unshrunk .img file; flash it with Raspberry Pi Imager."
