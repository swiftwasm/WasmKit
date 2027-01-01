#!/bin/sh
# Downloads a pinned unkernel release into ./kernel:
#   kernel/unkernel.wasm   the UP kernel bundle (from the `unkernel` npm package)
#   kernel/alpine.erofs    the Alpine distro image (from the GitHub release)
set -eu

VERSION=0.3.0-261211-8c60aa6
TGZ_SHA256=8171889657a74a951d824f1bc9ab8b0347b3f124aa313a3cf4f6acd64ec75a74
ALPINE_SHA256=562fe5903b78ff621cb06ba89c16a07a62eb951fbbad3a2873975a09541c28bc

cd "$(dirname "$0")"
mkdir -p kernel
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

check() { # file sha256
    if command -v sha256sum >/dev/null; then sum=$(sha256sum "$1" | cut -d' ' -f1)
    else sum=$(shasum -a 256 "$1" | cut -d' ' -f1); fi
    [ "$sum" = "$2" ] || { echo "$1: sha256 $sum, expected $2" >&2; exit 1; }
}

if [ ! -f kernel/unkernel.wasm ]; then
    echo "fetching unkernel $VERSION (npm package)"
    curl -fL# -o "$tmp/unkernel.tgz" "https://registry.npmjs.org/unkernel/-/unkernel-$VERSION.tgz"
    check "$tmp/unkernel.tgz" "$TGZ_SHA256"
    tar xzf "$tmp/unkernel.tgz" -C "$tmp" package/dist/unkernel.wasm
    mv "$tmp/package/dist/unkernel.wasm" kernel/unkernel.wasm
fi

if [ ! -f kernel/alpine.erofs ]; then
    echo "fetching the Alpine image"
    curl -fL# -o "$tmp/alpine.erofs" "https://github.com/pithings/unkernel/releases/download/v$VERSION/alpine.erofs"
    check "$tmp/alpine.erofs" "$ALPINE_SHA256"
    mv "$tmp/alpine.erofs" kernel/alpine.erofs
fi

echo "ready: kernel/unkernel.wasm, kernel/alpine.erofs"
