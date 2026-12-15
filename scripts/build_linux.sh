#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ "$(uname -s)" != Linux || "$(uname -m)" != x86_64 ]]; then
  echo "Build on an x86_64 Linux host." >&2
  exit 1
fi

if [[ ! -f linux/CMakeLists.txt ]]; then
  flutter create --platforms=linux --project-name=bcn_pos --org=com.bcncl .
fi
# Keep the executable name stable but set the visible window title.
sed -i 's/gtk_header_bar_set_title(header_bar, "bcn_pos")/gtk_header_bar_set_title(header_bar, "BCN POS")/g; s/gtk_window_set_title(window, "bcn_pos")/gtk_window_set_title(window, "BCN POS")/g' linux/runner/my_application.cc
flutter pub get
flutter analyze
flutter build linux --release "$@"

bundle=build/linux/x64/release/bundle
test -x "$bundle/bcn_pos"
version=$(sed -n 's/^version: *\([^+ ]*\).*/\1/p' pubspec.yaml | head -1)
test -n "$version"
mkdir -p dist
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
root="$stage/package"
mkdir -p "$root/DEBIAN" "$root/opt/bcn-pos" "$root/usr/bin" "$root/usr/share/applications" "$root/usr/share/pixmaps"
cp -a "$bundle/." "$root/opt/bcn-pos/"
cp assets/images/bcn_logo.png "$root/usr/share/pixmaps/bcn-pos.png"
ln -s /opt/bcn-pos/bcn_pos "$root/usr/bin/bcn-pos"
cat > "$root/usr/share/applications/bcn-pos.desktop" <<'EOF'
[Desktop Entry]
Name=BCN POS
Comment=Retail point of sale
Exec=/opt/bcn-pos/bcn_pos
Icon=bcn-pos
Terminal=false
Type=Application
Categories=Office;Finance;
EOF
cat > "$root/DEBIAN/control" <<EOF
Package: bcn-pos
Version: $version
Architecture: amd64
Maintainer: Business Centric Network
Depends: libgtk-3-0 | libgtk-3-0t64, libstdc++6, libsecret-1-0
Section: utils
Priority: optional
Description: BCN POS desktop application
 Retail point of sale connected to ERPNext.
EOF
dpkg-deb --root-owner-group --build "$root" "dist/bcn-pos_${version}_amd64.deb"
tar -C "$bundle" -czf "dist/bcn-pos_${version}_linux_x64.tar.gz" .
echo "Linux packages are in dist/"
