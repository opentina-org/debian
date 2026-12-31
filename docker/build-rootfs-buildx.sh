#!/bin/bash
# SPDX-License-Identifier: MIT
# buildx-based Debian lite rootfs. Uses BuildKit + QEMU binfmt to cross-build
# an arm64/armhf rootfs without debootstrap, host privilege, or a manually
# managed binfmt registration loop.
#
# Usage:
#   debian/docker/build-rootfs-buildx.sh [trixie|bookworm]
#
# Env:
#   ARCH=arm64|armhf           (default arm64)
#   DEBIAN_MIRROR
#   DEBIAN_SECURITY_MIRROR
#   ROOT_PASSWORD              (default root)
#   EXTRA_DEBS="pkg1 pkg2"     extra apt packages
#   OPENTINA_SERIAL_TTY        (default ttyS0)
#   MAKE_EXT4=1                also produce .ext4
#   ROOTFS_EXT4_MB=<int>       ext4 size in MB (default du(rootfs)+400)
#   HOST_UID / HOST_GID        chown out/ to host user (Docker passes these in)
#   QEMU_BINFMT_SETUP=0        skip registering qemu binfmt on host
#   QEMU_BINFMT_IMAGE          default tonistiigi/binfmt:latest
#   BUILDX_BUILDER             override builder (default: current)
#   DESKTOP=0|1                 desktop profile adds the HMI stack (default 0)
#   BASE_FLAVOR=-slim|          base image suffix; desktop defaults to standard
#   HOSTNAME=<name>             rootfs hostname (default debian-lite)
#   OPENTINA_CHROMIUM_DEB_URL   override arm64 OpenTina Chromium .deb URL ("" uses apt)
#   OPENTINA_CHROMIUM_DEB_SHA256 SHA-256 required when OPENTINA_CHROMIUM_DEB_URL is non-empty
#   OPENTINA_TARGET_BOARD       radxa_a7a or demo_aiot_a733_v3 for trimmed Mesa
#   OPENTINA_MESA_DEBS_TAR_URL  HTTPS URL or file:///absolute/path for arm64 OpenTina Mesa bundle ("" uses trixie-backports)
#   OPENTINA_MESA_DEBS_TAR_SHA256 SHA-256 required when OPENTINA_MESA_DEBS_TAR_URL is non-empty
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEBIAN_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

ARCH="${ARCH:-arm64}"
RELEASE="${1:-trixie}"

case "${RELEASE}" in
trixie | bookworm) ;;
*) echo "usage: $0 [trixie|bookworm]"; exit 1 ;;
esac

case "${ARCH}" in
arm64) PLATFORM="linux/arm64"; QEMU_ARCH="aarch64" ;;
armhf) PLATFORM="linux/arm/v7"; QEMU_ARCH="arm" ;;
*) echo "unsupported ARCH=${ARCH} (use arm64 or armhf)"; exit 1 ;;
esac

if ! command -v docker >/dev/null 2>&1; then
    echo "docker not found. Install Docker Engine."
    exit 1
fi
if ! docker buildx version >/dev/null 2>&1; then
    echo "docker buildx required (install docker-buildx-plugin or upgrade Docker)."
    exit 1
fi

# Register qemu binfmt if host can't directly execute the target arch.
HOSTM="$(uname -m)"
NEED_HOST_BINFMT=false
case "${HOSTM}" in
x86_64 | amd64)
    [ "${ARCH}" != "amd64" ] && NEED_HOST_BINFMT=true ;;
aarch64 | arm64)
    [ "${ARCH}" != "arm64" ] && NEED_HOST_BINFMT=true ;;
esac
if [ "${NEED_HOST_BINFMT}" = true ] && [ "${QEMU_BINFMT_SETUP:-1}" = "1" ]; then
    # BuildKit needs the F (fix) flag so the interpreter is available inside
    # containers. Distro qemu-user-static often registers without it; that
    # yields "exec /bin/sh: no such file or directory" on cross builds.
    # --install is a no-op if any qemu-$arch entry exists (including a
    # non-F distro one), so always uninstall first. Do not trust this
    # process's /proc: inside --docker, binfmt_misc is often hidden.
    QEMU_BINFMT_IMAGE="${QEMU_BINFMT_IMAGE:-tonistiigi/binfmt:latest}"
    echo "==> register qemu binfmt (with F flag) for ${ARCH} via ${QEMU_BINFMT_IMAGE}"
    docker run --rm --privileged "${QEMU_BINFMT_IMAGE}" --uninstall "qemu-${QEMU_ARCH}" >/dev/null || true
    docker run --rm --privileged "${QEMU_BINFMT_IMAGE}" --install "${ARCH}"
fi

TS="$(date +%Y%m%d-%H%M)"
OUT="${DEBIAN_DIR}/out"
mkdir -p "${OUT}"
RAW_TAR="${OUT}/.buildx-${RELEASE}-${ARCH}-${TS}.tar"
DESKTOP="${DESKTOP:-0}"
PROFILE_TAG="lite"; [ "${DESKTOP}" = "1" ] && PROFILE_TAG="desktop"
if [ -z "${BASE_FLAVOR+x}" ]; then
    BASE_FLAVOR="-slim"; [ "${DESKTOP}" = "1" ] && BASE_FLAVOR=""
fi
OUT_BASE="debian-${RELEASE}-${PROFILE_TAG}-${ARCH}-${TS}"
_env_hostname="$(printenv HOSTNAME 2>/dev/null || true)"
ROOTFS_HOSTNAME="${OPENTINA_DEBIAN_HOSTNAME:-${_env_hostname:-debian-${PROFILE_TAG}}}"
TAR_GZ="${OUT}/${OUT_BASE}.tar.gz"
EXT4_IMG="${OUT}/${OUT_BASE}.ext4"

# Keep an empty bind source for builds without a local bundle.
MESA_STAGE="${DEBIAN_DIR}/.mesa-staging"
mkdir "$MESA_STAGE"
trap 'rm -rf "$MESA_STAGE"' EXIT
: > "$MESA_STAGE/.keep"

# Snapshot OPENTINA_OEM_DIR into the build context so Dockerfile.rootfs can
# COPY it unconditionally. Always present (empty = no-op); cleaned on exit.
OEM_STAGE="${DEBIAN_DIR}/.oem-staging"
rm -rf "${OEM_STAGE}"
mkdir -p "${OEM_STAGE}"
trap 'rm -rf "${OEM_STAGE}" "${MESA_STAGE}"' EXIT
if [ -n "${OPENTINA_OEM_DIR:-}" ]; then
    if [ -d "${OPENTINA_OEM_DIR}" ]; then
        echo "==> OEM staging: ${OPENTINA_OEM_DIR} -> ${OEM_STAGE}"
        cp -a "${OPENTINA_OEM_DIR}/." "${OEM_STAGE}/"
    else
        echo "OPENTINA_OEM_DIR=${OPENTINA_OEM_DIR} is set but not a directory" >&2
        exit 1
    fi
fi

# OpenTina custom packages (OPENTINA_CUSTOM_DEBS): .debs built by the
# build_<repo> components (scripts/custom-pkg.sh) land in
# output/<BOARD>/custom-debs/. Stage them alongside OEM so the Dockerfile
# installs both through the same fail-fast path; separate staging so the
# customer channel stays untouched.
CUSTOM_STAGE="${DEBIAN_DIR}/.custom-debs"
rm -rf "${CUSTOM_STAGE}"
if [ -n "${OPENTINA_CUSTOM_DEBS_DIR:-}" ] && [ -d "${OPENTINA_CUSTOM_DEBS_DIR}" ]; then
    mkdir -p "${CUSTOM_STAGE}/packages"
    # -dbgsym is debug symbols; keep it out of the image.
    find "${OPENTINA_CUSTOM_DEBS_DIR}" -maxdepth 1 -name '*.deb' ! -name '*-dbgsym_*' \
        -exec cp {} "${CUSTOM_STAGE}/packages/" \;
    if [ -n "$(ls -A "${CUSTOM_STAGE}/packages" 2>/dev/null)" ]; then
        echo "==> custom-debs staging: ${OPENTINA_CUSTOM_DEBS_DIR} -> ${CUSTOM_STAGE}"
        cp -a "${CUSTOM_STAGE}/." "${OEM_STAGE}/"
    fi
    rm -rf "${CUSTOM_STAGE}"
fi

BUILDER_ARG=()
[ -n "${BUILDX_BUILDER:-}" ] && BUILDER_ARG=(--builder "${BUILDX_BUILDER}")

CHROMIUM_ARGS=()
if [ "${DESKTOP}" = "1" ] && [ "${ARCH}" = "arm64" ]; then
    if [ -n "${OPENTINA_CHROMIUM_DEB_URL+x}" ]; then
        if [ -n "${OPENTINA_CHROMIUM_DEB_URL}" ]; then
            _chromium_sha="${OPENTINA_CHROMIUM_DEB_SHA256:-}"
            case "${#_chromium_sha}:${_chromium_sha}" in
                64:*[!0-9a-fA-F]*)
                    echo "OPENTINA_CHROMIUM_DEB_SHA256 (64-char hex SHA-256) is required when OPENTINA_CHROMIUM_DEB_URL is set" >&2
                    exit 1 ;;
                64:*) ;;
                *)
                    echo "OPENTINA_CHROMIUM_DEB_SHA256 (64-char hex SHA-256) is required when OPENTINA_CHROMIUM_DEB_URL is set" >&2
                    exit 1 ;;
            esac
            CHROMIUM_ARGS=(
                --build-arg "CHROMIUM_DEB_URL=${OPENTINA_CHROMIUM_DEB_URL}"
                --build-arg "CHROMIUM_DEB_SHA256=${OPENTINA_CHROMIUM_DEB_SHA256}"
            )
        else
            CHROMIUM_ARGS=(
                --build-arg "CHROMIUM_DEB_URL="
                --build-arg "CHROMIUM_DEB_SHA256="
            )
        fi
    elif [ -n "${OPENTINA_CHROMIUM_DEB_SHA256+x}" ]; then
        echo "OPENTINA_CHROMIUM_DEB_URL is required when OPENTINA_CHROMIUM_DEB_SHA256 is set" >&2
        exit 1
    fi
fi

MESA_ARGS=()
if [[ "$DESKTOP" == 1 && "$RELEASE" == "trixie" && "$ARCH" == arm64 ]]; then
    if [[ -n "${OPENTINA_MESA_DEBS_TAR_URL:-}" ]]; then
        case "${OPENTINA_TARGET_BOARD:-}" in
            radxa_a7a|demo_aiot_a733_v3) ;;
            *) echo "Trimmed Mesa requires an A733 OPENTINA_TARGET_BOARD" >&2; exit 1 ;;
        esac
        if [[ ! "${OPENTINA_MESA_DEBS_TAR_SHA256:-}" =~ ^[0-9a-fA-F]{64}$ ]]; then
            echo "OPENTINA_MESA_DEBS_TAR_SHA256 must be a SHA-256 digest" >&2
            exit 1
        fi
        mesa_url="$OPENTINA_MESA_DEBS_TAR_URL"
        case "$mesa_url" in
            file:///*)
                mesa_file="${mesa_url#file://}"
                [[ -f "$mesa_file" ]] || { echo "Missing Mesa bundle" >&2; exit 1; }
                printf '%s  %s\n' "$OPENTINA_MESA_DEBS_TAR_SHA256" "$mesa_file" | sha256sum --strict -c -
                cp "$mesa_file" "$MESA_STAGE/mesa.tar.gz"
                mesa_url=file:///run/mesa/mesa.tar.gz ;;
            https://*) ;;
            *) echo "Use HTTPS or an absolute file URL for Mesa" >&2; exit 1 ;;
        esac
        MESA_ARGS+=(--build-arg "MESA_DEBS_TAR_URL=$mesa_url"
                    --build-arg "MESA_DEBS_TAR_SHA256=$OPENTINA_MESA_DEBS_TAR_SHA256")
    elif [[ -n "${OPENTINA_MESA_DEBS_TAR_SHA256:-}" ]]; then
        echo "OPENTINA_MESA_DEBS_TAR_URL is required with a digest" >&2
        exit 1
    fi
fi

echo "==> buildx build --platform=${PLATFORM} -f docker/Dockerfile.rootfs (SUITE=${RELEASE})"
docker buildx build "${BUILDER_ARG[@]}" \
    --platform "${PLATFORM}" \
    --progress "${BUILDX_PROGRESS:-auto}" \
    -f "${SCRIPT_DIR}/Dockerfile.rootfs" \
    --build-arg "SUITE=${RELEASE}" \
    --build-arg "DEBIAN_MIRROR=${DEBIAN_MIRROR:-http://deb.debian.org/debian}" \
    --build-arg "DEBIAN_SECURITY_MIRROR=${DEBIAN_SECURITY_MIRROR:-http://security.debian.org/debian-security}" \
    --build-arg "ROOT_PASSWORD=${ROOT_PASSWORD:-root}" \
    --build-arg "HOSTNAME=${ROOTFS_HOSTNAME}" \
    --build-arg "EXTRA_DEBS=${EXTRA_DEBS:-}" \
    --build-arg "SERIAL_TTY=${OPENTINA_SERIAL_TTY:-ttyS0}" \
    --build-arg "DESKTOP=${DESKTOP}" \
    --build-arg "BASE_FLAVOR=${BASE_FLAVOR}" \
    --build-arg "SERIAL_FIX=${SERIAL_FIX:-0}" \
    "${CHROMIUM_ARGS[@]}" \
    "${MESA_ARGS[@]}" \
    -o "type=tar,dest=${RAW_TAR}" \
    "${DEBIAN_DIR}"

# buildx -o type=tar emits the filesystem at root '/'; downstream mk-image.sh
# uses tar --strip-components=1 on a top-level 'rootfs/' dir, so re-wrap.
WRAP_DIR="$(mktemp -d -t opentina-buildx.XXXXXX)"
trap 'rm -rf "${WRAP_DIR}" "${OEM_STAGE}" "${RAW_TAR}" "${MESA_STAGE}"' EXIT
mkdir -p "${WRAP_DIR}/rootfs"

_owner_uid="${HOST_UID:-$(id -u)}"
_owner_gid="${HOST_GID:-$(id -g)}"

# fakeroot keeps root ownership across extract/repack/mkfs; a non-root build
# otherwise owns every file, breaking setuid binaries (mount -> EPERM).
if command -v fakeroot >/dev/null 2>&1; then
    FAKEROOT="fakeroot --"
else
    echo "WARNING: no fakeroot; rootfs owned by build user, setuid binaries broken" >&2
    FAKEROOT=""
fi

PATH="${PATH}:/usr/sbin:/sbin"
_host_mkfs=0
command -v mkfs.ext4 >/dev/null 2>&1 && _host_mkfs=1

echo "==> unpack + repack${MAKE_EXT4:+ + mkfs} under fakeroot (preserve root ownership)"
${FAKEROOT} bash -e -c '
    has_host_map() {
        awk -v ip="$1" -v h="$2" "{ sub(/#.*/, \"\"); if (\$1 == ip) for (i = 2; i <= NF; i++) if (\$i == h) f = 1 } END { exit !f }" "$3"
    }
    raw=$1; wrap=$2; targz=$3; make_ext4=$4; host_mkfs=$5; ext4=$6; mb=$7; def_host=$8
    tar --numeric-owner -xpf "$raw" -C "$wrap/rootfs"
    # BuildKit supplies /etc/hosts during RUN and omits it from the export.
    # Preserve any overlay entries while ensuring localhost and image hostname mappings exist.
    etc="$wrap/rootfs/etc"
    if [ ! -L "$etc/hosts" ]; then
        name=$(tr -d "\r\n" < "$etc/hostname" 2>/dev/null || true)
        if [ -z "$name" ]; then
            name="$def_host"
            printf "%s\n" "$name" > "$etc/hostname"
        fi
        [ -f "$etc/hosts" ] || : > "$etc/hosts"
        [ ! -s "$etc/hosts" ] || [ -z "$(tail -c 1 "$etc/hosts")" ] || printf "\n" >> "$etc/hosts"
        has_host_map "127.0.0.1" "localhost" "$etc/hosts" || printf "127.0.0.1\tlocalhost\n" >> "$etc/hosts"
        if [ -n "$name" ] && [ "$name" != "localhost" ]; then
            has_host_map "127.0.1.1" "$name" "$etc/hosts" || printf "127.0.1.1\t%s\n" "$name" >> "$etc/hosts"
        fi
        has_host_map "::1" "localhost" "$etc/hosts" || printf "::1\tlocalhost ip6-localhost ip6-loopback\n" >> "$etc/hosts"
        chown 0:0 "$etc/hosts" 2>/dev/null || true
        chmod 0644 "$etc/hosts"
    fi
    tar --numeric-owner -cpf - -C "$wrap" rootfs | gzip -9 > "$targz.tmp"
    if [ "$make_ext4" = "1" ] && [ "$host_mkfs" = "1" ]; then
        [ -n "$mb" ] || { mb=$(du -sm "$wrap/rootfs" | cut -f1); mb=$((mb + 400)); }
        rm -f "$ext4"
        mkfs.ext4 -d "$wrap/rootfs" -L rootfs -m 0 -F "$ext4" "${mb}M" >/dev/null
    fi
' _ "${RAW_TAR}" "${WRAP_DIR}" "${TAR_GZ}" "${MAKE_EXT4:-0}" "${_host_mkfs}" "${EXT4_IMG}" "${ROOTFS_EXT4_MB:-}" "${ROOTFS_HOSTNAME}" \
    || { echo "fakeroot unpack/repack/mkfs failed"; exit 1; }

mv -f "${TAR_GZ}.tmp" "${TAR_GZ}"
chown "${_owner_uid}:${_owner_gid}" "${TAR_GZ}" 2>/dev/null || true

# no host mkfs.ext4: extract + mkfs as root in a container (root-owned).
if [ "${MAKE_EXT4:-0}" = "1" ] && [ "${_host_mkfs}" = "0" ]; then
    MB="${ROOTFS_EXT4_MB:-}"
    [ -n "${MB}" ] || MB="$(du -sm "${WRAP_DIR}/rootfs" | awk '{print $1+400}')"
    FALLBACK_IMAGE="${OPENTINA_MKE2FS_IMAGE:-opentina-buildenv:24.04}"
    _ext4_base="$(basename "${EXT4_IMG}")"
    _tar_base="$(basename "${TAR_GZ}")"
    _pre=""
    if ! docker image inspect "${FALLBACK_IMAGE}" >/dev/null 2>&1; then
        FALLBACK_IMAGE="ubuntu:24.04"
        _pre="apt-get update -qq && apt-get install -y -qq e2fsprogs >/dev/null &&"
    fi
    echo "==> host has no mkfs.ext4; using ${FALLBACK_IMAGE} (extract + mkfs as root in container)"
    rm -f "${EXT4_IMG}"
    docker run --rm \
        -v "${OUT}:/out" \
        --user 0:0 \
        "${FALLBACK_IMAGE}" \
        bash -c "set -e; ${_pre} mkdir -p /r && tar --numeric-owner --strip-components=1 -xzpf /out/${_tar_base} -C /r && mkfs.ext4 -d /r -L rootfs -m 0 -F /out/${_ext4_base} ${MB}M >/dev/null && chown ${_owner_uid}:${_owner_gid} /out/${_ext4_base}" \
        || { echo "docker mkfs.ext4 failed"; exit 1; }
fi

[ "${MAKE_EXT4:-0}" = "1" ] && chown "${_owner_uid}:${_owner_gid}" "${EXT4_IMG}" 2>/dev/null || true

echo "Done: ${TAR_GZ}"
ls -lh "${TAR_GZ}" "${EXT4_IMG}" 2>/dev/null || ls -lh "${TAR_GZ}"
