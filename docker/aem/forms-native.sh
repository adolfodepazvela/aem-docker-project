#!/usr/bin/env bash
# Native OS libraries for the AEM Forms add-on on Oracle Linux / RHEL 8+ (runs as root at image build).
#
# Source: Adobe Experience League, "Installing 32 bit version of shared libraries"
#   https://experienceleague.adobe.com/en/docs/experience-manager-learn/forms/adaptive-forms/installing-aem-form-on-linux
# Adobe's rules: install the latest 64-bit editions first, then the 32-bit (i686) editions
# (libicu needs both), then create libcurl.so / libcrypto.so / libssl.so symlinks in /usr/lib
# pointing to the newest 32-bit versions.
#
# i686 multilib packages only exist for x86_64. On aarch64 (e.g. Apple Silicon) only the
# 64-bit libraries are installed; Forms native features (PDF/XFA rendering) are not supported there.
set -euo pipefail

PKGS="expat fontconfig freetype glibc libcurl libICE libicu libSM libuuid libX11 libXau libxcb
libXext libXinerama libXrandr libXrender nss-softokn-freebl zlib openssl-libs"
# Fonts so rendering works out of the box (not part of Adobe's list).
FONTS="dejavu-sans-fonts dejavu-serif-fonts dejavu-sans-mono-fonts"

# shellcheck disable=SC2086
dnf -y install $PKGS $FONTS

arch="$(uname -m)"
if [ "$arch" = "x86_64" ]; then
  # shellcheck disable=SC2046
  dnf -y install $(for p in $PKGS; do printf '%s.i686 ' "$p"; done)
  newest() { find /usr/lib -maxdepth 1 -name "$1" -type f 2>/dev/null | sort -V | tail -n1; }
  for lib in libcurl libcrypto libssl; do
    target="$(newest "$lib.so.*")"
    [ -n "$target" ] || { echo "forms-native: no 32-bit $lib found in /usr/lib" >&2; exit 1; }
    ln -sfn "$target" "/usr/lib/$lib.so"
    echo "forms-native: /usr/lib/$lib.so -> $target"
  done
else
  echo "forms-native: $arch has no i686 multilib - installed 64-bit libraries only." >&2
  echo "forms-native: AEM Forms native features (PDF/XFA) are not supported on $arch." >&2
fi

dnf clean all
rm -rf /var/cache/dnf
