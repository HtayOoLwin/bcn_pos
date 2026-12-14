#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
ROOT="$PWD"
if [[ "$(uname -s)" != Linux || "$(uname -m)" != x86_64 ]]; then
  echo "Build on an x86_64 Linux desktop (Ubuntu/Debian)." >&2
  exit 1
fi
for cmd in flutter dpkg-deb convert; do
  command -v "$cmd" >/dev/null || { echo "Missing tool: $cmd" >&2; exit 1; }
done
# Generate only the missing Linux runner, leaving Windows and Dart files intact.
if [[ ! -f linux/CMakeLists.txt ]]; then
  scaffold="$(mktemp -d)"
  trap 'rm -rf "$scaffold"' EXIT
  flutter create --platforms=linux --project-name=bcn_pos --org=com.bcncl --no-pub "$scaffold/bcn_pos"
  cp -a "$scaffold/bcn_pos/linux" "$ROOT/linux"
  rm -rf "$scaffold"
  trap - EXIT
fi
version="$(sed -nE 's/^version:[[:space:]]*([0-9]+\.[0-9]+\.[0-9]+)(\+([0-9]+))?.*/\1-\3/p' pubspec.yaml | head -n 1)"
version="${version%-}"
[[ -n "$version" ]] || { echo "Missing app version" >&2; exit 1; }
flutter pub get
flutter build linux --release
bundle="$ROOT/build/linux/x64/release/bundle"
[[ -x "$bundle/bcn_pos" && -f "$bundle/lib/libflutter_linux_gtk.so" && -f "$bundle/data/icudtl.dat" && -f "$bundle/lib/libapp.so" ]] || { echo "Incomplete Flutter bundle" >&2; exit 1; }

stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/DEBIAN" "$stage/opt/bcn-pos" "$stage/usr/bin" \
  "$stage/usr/share/applications" "$stage/usr/share/icons/hicolor/256x256/apps" "$ROOT/dist"
cp -a "$bundle/." "$stage/opt/bcn-pos/"
# Keep the complete company logo, including the company name and tagline.
convert "$ROOT/assets/images/bcn_logo.png" -resize 256x256 -background white -gravity center -extent 256x256 \
  "$stage/usr/share/icons/hicolor/256x256/apps/bcn-pos.png"
cat > "$stage/usr/bin/bcn-pos" <<'EOF'
#!/bin/sh
exec /opt/bcn-pos/bcn_pos "$@"
EOF
chmod 755 "$stage/usr/bin/bcn-pos"
cat > "$stage/usr/share/applications/bcn-pos.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=BCN POS
Comment=BCN Retail Point of Sale
Exec=/usr/bin/bcn-pos
Icon=bcn-pos
Terminal=false
Categories=Office;Finance;
EOF
# Derive dependencies from the actual linked bundle using Debian tooling.
# Include runtime libraries used via dynamic loading and desktop keyring.
command -v dpkg-shlibdeps >/dev/null || { echo "Install dpkg-dev" >&2; exit 1; }
mkdir -p "$stage/debian"
cat > "$stage/debian/control" <<'EOF'
Source: bcn-pos
Section: utils
Priority: optional
Maintainer: BCN <support@bcncl.com>
Package: bcn-pos
Architecture: amd64
Description: BCN Retail Point of Sale
EOF
elf_args=()
while IFS= read -r -d '' f; do
  if file -b "$f" | grep -q '^ELF '; then
    elf_args+=("-e$f")
  fi
done < <(find "$stage/opt/bcn-pos" -type f -print0)
deps="$(cd "$stage" && dpkg-shlibdeps -O -l"$stage/opt/bcn-pos/lib" "${elf_args[@]}")"
deps="${deps#shlibs:Depends=}"
rm -rf "$stage/debian"
cat > "$stage/DEBIAN/control" <<EOF
Package: bcn-pos
Version: $version
Architecture: amd64
Section: utils
Priority: optional
Maintainer: BCN <support@bcncl.com>
Depends: ${deps:+$deps, }libsecret-1-0, libsqlite3-0
Recommends: gnome-keyring
Description: BCN Retail Point of Sale
 Flutter desktop POS application for ERPNext.
EOF
chmod 755 "$stage"
output="$ROOT/dist/bcn-pos_${version}_amd64.deb"
dpkg-deb --root-owner-group --build "$stage" "$output"
dpkg-deb --info "$output"
echo "Installer ready: $output"
