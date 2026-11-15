#!/usr/bin/env bash
# tools/aur-release.sh — gets aur/ ready for the AUR, for the version in the VERSION file.
#
# Before running it, the release has to be on GitHub as a tag:
#   git tag v1.4.1 && git push origin v1.4.1        (with your version number)
#
# What it does: downloads that tag's source from GitHub, puts the version and the download's checksum
# in aur/PKGBUILD, and writes aur/.SRCINFO. It doesn't upload anything. The last step is yours:
#   git clone ssh://aur@aur.archlinux.org/waterbear.git ~/aur-waterbear     (once; needs an AUR account + SSH key)
#   cp aur/PKGBUILD aur/.SRCINFO ~/aur-waterbear/ && cd ~/aur-waterbear
#   git add PKGBUILD .SRCINFO && git commit -m "waterbear 1.4.1" && git push
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT/aur"
command -v makepkg > /dev/null || { echo "This needs makepkg (it comes with Arch's pacman)." >&2; exit 1; }

ver=$(tr -d '[:space:]' < "$ROOT/VERSION")
url="https://github.com/ThomasCochran/waterbear/archive/refs/tags/v$ver.tar.gz"
tmp=$(mktemp); trap 'rm -f "$tmp"' EXIT

echo "==> Downloading v$ver from GitHub"
if ! curl -fsSL -o "$tmp" "$url"; then
    echo "Couldn't download $url" >&2
    echo "Is the tag on GitHub yet?   git tag v$ver && git push origin v$ver" >&2
    exit 1
fi
sum=$(sha256sum "$tmp" | cut -d' ' -f1)

# The tag has to hold the same version, or the package would install something else than it says
tagged=$(tar -xzOf "$tmp" "waterbear-$ver/VERSION" 2> /dev/null | tr -d '[:space:]') || tagged=""
if [[ "$tagged" != "$ver" ]]; then
    echo "The tag v$ver on GitHub has VERSION '${tagged:-missing}', not $ver. Tag the commit that sets it." >&2
    exit 1
fi

sed -i -e "s/^pkgver=.*/pkgver=$ver/" -e "s/^pkgrel=.*/pkgrel=1/" -e "s/^sha256sums=.*/sha256sums=('$sum')/" PKGBUILD
makepkg --printsrcinfo > .SRCINFO

echo "==> aur/PKGBUILD and aur/.SRCINFO are ready for $ver"
echo "    Try it first:   (cd aur && makepkg -si)"
echo "    Then publish it: see the steps at the top of tools/aur-release.sh"
