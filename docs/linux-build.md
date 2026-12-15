# BCN POS Linux build

Build on Ubuntu 24.04 x86_64 (or a compatible Linux desktop) with the same Flutter SDK used for this project, including Dart 3.12.2 or newer compatible with pubspec.yaml.

```bash
sudo apt update
sudo apt install -y clang cmake ninja-build pkg-config libgtk-3-dev libstdc++-12-dev libsecret-1-dev libjsoncpp-dev liblzma-dev libcups2-dev dpkg-dev
flutter doctor -v
bash scripts/build_linux.sh
```

The script generates the Linux runner when absent, sets its display title, analyzes the project, builds the release bundle, and packages it into dist/. It does not change the server URL unless a build argument is supplied. For a fixed client URL, pass `--dart-define=BCN_SERVER_URL=https://your-site.frappe.cloud`.

Install using `sudo apt install ./dist/bcn-pos_1.0.0_amd64.deb` (adjust the version as required). Launch BCN POS from the desktop menu or run `bcn-pos`. The tar.gz contains the complete portable bundle; extract the entire archive before running bcn_pos.

Linux printing, secure storage, catalog sync, payments and shift closing must be tested on the target desktop. Build and package compatibility is not guaranteed on older distributions; build on the oldest supported target. The desktop session may require an unlocked Secret Service keyring.
