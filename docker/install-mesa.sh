#!/bin/sh
# SPDX-License-Identifier: MIT
# Install the six matched binaries from an OpenTina A733 Mesa bundle.
set -eu

fail() {
    echo "OpenTina Mesa: $*" >&2
    exit 1
}

[ "$SUITE" = "trixie" ] || fail "expected trixie"
[ "$(dpkg --print-architecture)" = arm64 ] || fail "expected arm64"
case "$MESA_DEBS_TAR_SHA256" in
    *[!0-9A-Fa-f]*) fail "invalid SHA-256" ;;
esac
[ "${#MESA_DEBS_TAR_SHA256}" -eq 64 ] || fail "invalid SHA-256"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
case "$MESA_DEBS_TAR_URL" in
    file:///run/mesa/mesa.tar.gz) archive=/run/mesa/mesa.tar.gz ;;
    https://*)
        archive="$work/mesa.tar.gz"
        curl --proto '=https' --proto-redir '=https' -fsSL --retry 3 \
            -o "$archive" "$MESA_DEBS_TAR_URL" ;;
    *) fail "expected an HTTPS URL or a staged bundle" ;;
esac
printf '%s  %s\n' "$MESA_DEBS_TAR_SHA256" "$archive" | sha256sum --strict -c -
tar --no-same-owner -xzf "$archive"

packages="mesa-libgallium libgbm1 libegl-mesa0 libglx-mesa0 libgl1-mesa-dri mesa-vulkan-drivers"
set -- ./*.deb
[ "$#" -eq 6 ] || fail "expected six packages"
version=
for pkg in $packages; do
    set -- ./"${pkg}"_*_arm64.deb
    if [ "$#" -ne 1 ] || [ ! -f "$1" ] || [ -L "$1" ]; then
        fail "expected one $pkg"
    fi
    [ "$(dpkg-deb -f "$1" Package)" = "$pkg" ] || fail "unexpected package $1"
    [ "$(dpkg-deb -f "$1" Architecture)" = arm64 ] || fail "unexpected architecture $1"
    current=$(dpkg-deb -f "$1" Version)
    case "$current" in
        *+opentina*~deb13u*) ;;
        *) fail "expected OpenTina trixie packages" ;;
    esac
    version=${version:-$current}
    [ "$version" = "$current" ] || fail "mixed Mesa versions"
done

# Prevent an archive upgrade from replacing only part of the stack.
cat > /etc/apt/preferences.d/opentina-mesa <<EOF
Package: $packages
Pin: version $version
Pin-Priority: 990

Package: $packages
Pin: release *
Pin-Priority: 50
EOF
apt-get -y --no-remove install --no-install-recommends ./*.deb
for pkg in $packages; do
    [ "$(dpkg-query -W -f='${Version}' "$pkg")" = "$version" ] || fail "unexpected installed $pkg version"
done
