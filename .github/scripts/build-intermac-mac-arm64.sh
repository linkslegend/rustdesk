#!/usr/bin/env bash
# Baut das macOS-arm64-DMG lokal auf einem Apple-Chip-Mac, mit denselben Schritten wie der macOS-Job in
# .github/workflows/build-intermac.yml. Versionen (RustDesk, Rust, Flutter, vcpkg) kommen aus diesem Workflow.
#
#   .github/scripts/build-intermac-mac-arm64.sh [dev|de]
#
# Gebaut wird der committete Stand (HEAD) in einer eigenen Kopie unter $INTERMAC_BUILD/src; das Arbeitsverzeichnis
# bleibt unverändert. Werte der Umgebung: $INTERMAC_BUILD/<umgebung>.env mit RUSTDESK_HOST, RUSTDESK_KEY, RUSTDESK_API.
# Ergebnis: dist/mac-arm64/
set -euo pipefail

UMGEBUNG="${1:-dev}"
GH_REPOSITORY="${GH_REPOSITORY:-linkslegend/rustdesk}"
B="${INTERMAC_BUILD:-$HOME/intermac-build}"
REPO="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
SRC="$B/src"

fail() { echo "Fehler: $*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$*"; }

[[ "$UMGEBUNG" == dev || "$UMGEBUNG" == de ]] || fail "Umgebung muss dev oder de sein."
[[ "$(uname -s) $(uname -m)" == "Darwin arm64" ]] || fail "Nur auf einem Mac mit Apple-Chip."
for tool in brew gh git python3 xcodebuild cmake ninja pkg-config autoconf automake glibtoolize pod create-dmg gsed; do
  command -v "$tool" >/dev/null || fail "$tool fehlt (siehe Anleitung: Xcode, gh, brew install ...)."
done
[[ -f "$(brew --prefix llvm)/lib/libclang.dylib" ]] || fail "llvm fehlt (brew install llvm)."
[[ -f "$B/$UMGEBUNG.env" ]] || fail "$B/$UMGEBUNG.env fehlt."

step "Quelltext (HEAD) nach $SRC"
mkdir -p "$B"
[[ -d "$SRC/.git" ]] || git clone --quiet "$REPO" "$SRC"
COMMIT="$(git -C "$REPO" rev-parse HEAD)"
git -C "$SRC" fetch --quiet "$REPO" "$COMMIT"
git -C "$SRC" checkout --quiet --force "$COMMIT"
# Auch ignorierte Dateien weg (z. B. vom Branding erzeugte), wie bei einem frischen CI-Checkout; nur der Rust-Cache bleibt.
git -C "$SRC" clean -fdxq -e /target
git -C "$SRC" submodule update --quiet --init --recursive --force
git -C "$SRC" submodule foreach --quiet --recursive git clean -fdxq
cd "$SRC"

workflow_value() { sed -n "s/^  $1: \"\([^\"]*\)\".*/\1/p" .github/workflows/build-intermac.yml; }
VERSION="$(workflow_value VERSION)"
RUST_VERSION="$(workflow_value MAC_RUST_VERSION)"
FLUTTER_VERSION="$(workflow_value FLUTTER_MACOS_ARM_VERSION)"
VCPKG_COMMIT_ID="$(workflow_value VCPKG_COMMIT_ID)"
[[ -n "$VERSION" && -n "$RUST_VERSION" && -n "$FLUTTER_VERSION" && -n "$VCPKG_COMMIT_ID" ]] || fail "Versionen nicht im Workflow gefunden."

export RUSTUP_HOME="$B/rustup" CARGO_HOME="$B/cargo" PUB_CACHE="$B/pub-cache" VCPKG_ROOT="$B/vcpkg"
export VCPKG_DEFAULT_TRIPLET=arm64-osx LANG=en_US.UTF-8
FLUTTER="$B/flutter-$FLUTTER_VERSION"
export PATH="$FLUTTER/bin:$CARGO_HOME/bin:$PATH"

step "Rust $RUST_VERSION"
if [[ ! -x "$CARGO_HOME/bin/rustup" ]]; then
  tmp="$(mktemp -d)"
  curl -fsSLo "$tmp/rustup-init" https://static.rust-lang.org/rustup/dist/aarch64-apple-darwin/rustup-init
  chmod +x "$tmp/rustup-init"
  "$tmp/rustup-init" -y --no-modify-path --profile minimal --default-toolchain none
fi
rustup toolchain install "$RUST_VERSION" --profile minimal -c rustfmt -t aarch64-apple-darwin
export RUSTUP_TOOLCHAIN="$RUST_VERSION"

step "Flutter $FLUTTER_VERSION"
[[ -d "$FLUTTER" ]] || git clone --quiet --depth 1 -b "$FLUTTER_VERSION" https://github.com/flutter/flutter.git "$FLUTTER"
# 3.44 schaltet Swift Package Manager ein; alle Plugins haben noch ein podspec.
flutter config --no-enable-swift-package-manager >/dev/null
# https://github.com/flutter/flutter/issues/133533
gsed -i 's/^\( *\)_setFramesEnabledState(false);/\1\/\/_setFramesEnabledState(false);/' "$FLUTTER/packages/flutter/lib/src/scheduler/binding.dart"
grep -q '//_setFramesEnabledState(false);' "$FLUTTER/packages/flutter/lib/src/scheduler/binding.dart" || fail "Flutter-Workaround greift nicht."
flutter --version

# Der vcpkg-Port aom verlangt nasm auch auf arm64. Das macOS-Binary von nasm.org (wie im Workflow) ist nur x86_64
# und braucht Rosetta, nasm 3.x ist inkompatibel; deshalb 2.16.03 aus dem Quelltext.
NASM_VERSION="2.16.03"
NASM_DIR="$B/tools/nasm-$NASM_VERSION"
step "NASM $NASM_VERSION"
if [[ ! -x "$NASM_DIR/bin/nasm" ]]; then
  tmp="$(mktemp -d)"
  curl -fsSLo "$tmp/nasm.tar.xz" "https://www.nasm.us/pub/nasm/releasebuilds/$NASM_VERSION/nasm-$NASM_VERSION.tar.xz"
  echo "1412a1c760bbd05db026b6c0d1657affd6631cd0a63cddb6f73cc6d4aa616148  $tmp/nasm.tar.xz" | shasum -a 256 -c -
  tar -xf "$tmp/nasm.tar.xz" -C "$tmp"
  (cd "$tmp/nasm-$NASM_VERSION" && ./configure --prefix="$NASM_DIR" >/dev/null && make -j"$(sysctl -n hw.ncpu)" >/dev/null && make install >/dev/null)
fi
export PATH="$NASM_DIR/bin:$PATH"
nasm --version

step "vcpkg"
[[ -d "$VCPKG_ROOT/.git" ]] || git clone --quiet https://github.com/microsoft/vcpkg.git "$VCPKG_ROOT"
git -C "$VCPKG_ROOT" cat-file -e "$VCPKG_COMMIT_ID^{commit}" 2>/dev/null || git -C "$VCPKG_ROOT" fetch --quiet origin
git -C "$VCPKG_ROOT" checkout --quiet "$VCPKG_COMMIT_ID"
[[ -x "$VCPKG_ROOT/vcpkg" ]] || "$VCPKG_ROOT/bootstrap-vcpkg.sh" -disableMetrics
"$VCPKG_ROOT/vcpkg" install --x-install-root="$VCPKG_ROOT/installed"

step "Server-Voreinstellung und Branding ($UMGEBUNG)"
(
  set -a
  # shellcheck disable=SC1090
  . "$B/$UMGEBUNG.env"
  set +a
  python3 .github/scripts/apply-intermac-config.py
)
python3 .github/scripts/apply-intermac-branding.py
PATH="$(brew --prefix gnu-sed)/libexec/gnubin:$PATH" bash .github/patches/apply_flutter_3.44_source_patches.sh

# Die Bridge erzeugt der Workflow auf Linux (kein macOS-Runner nötig); lokal wird sie nicht generiert.
step "Bridge-Dateien aus GitHub Actions"
BRIDGE_PATHS=(src/flutter_ffi.rs flutter/pubspec.yaml flutter/pubspec.lock libs/hbb_common .github/workflows/bridge.yml)
BRIDGE_RUN=""
while read -r run sha; do
  if git -C "$REPO" cat-file -e "$sha^{commit}" 2>/dev/null && git -C "$REPO" diff --quiet "$sha" "$COMMIT" -- "${BRIDGE_PATHS[@]}"; then
    BRIDGE_RUN="$run"
    break
  fi
done < <(gh api "repos/$GH_REPOSITORY/actions/artifacts?name=bridge-artifact-flutter-3.44&per_page=50" \
  --jq '.artifacts[] | select(.expired | not) | "\(.workflow_run.id) \(.workflow_run.head_sha)"')
[[ -n "$BRIDGE_RUN" ]] || fail "Keine passende Bridge gefunden: den Workflow für diesen Stand einmal starten (Job generate-bridge)."
bridge="$(mktemp -d)"
gh run download "$BRIDGE_RUN" --repo "$GH_REPOSITORY" -n bridge-artifact-flutter-3.44 -D "$bridge"
cp -R "$bridge/." "$SRC/"
echo "Bridge aus Run $BRIDGE_RUN"

step "RustDesk $VERSION bauen"
MIN_MACOS_VERSION="12.3"
gsed -i "s/MACOSX_DEPLOYMENT_TARGET\=[0-9]*.[0-9]*/MACOSX_DEPLOYMENT_TARGET=${MIN_MACOS_VERSION}/" build.py
gsed -i "s/platform :osx, '.*'/platform :osx, '${MIN_MACOS_VERSION}'/" flutter/macos/Podfile
gsed -i "s/osx_minimum_system_version = \"[0-9]*.[0-9]*\"/osx_minimum_system_version = \"${MIN_MACOS_VERSION}\"/" Cargo.toml
gsed -i "s/MACOSX_DEPLOYMENT_TARGET = [0-9]*.[0-9]*;/MACOSX_DEPLOYMENT_TARGET = ${MIN_MACOS_VERSION};/" flutter/macos/Runner.xcodeproj/project.pbxproj
# Neuere Xcode-Versionen (ab 27) brechen bei CocoaPods-Targets unter macOS 12.0 ab; flutter reicht die Variable
# als Build-Einstellung an alle Targets weiter.
export FLUTTER_XCODE_MACOSX_DEPLOYMENT_TARGET="$MIN_MACOS_VERSION"
APP="$SRC/flutter/build/macos/Build/Products/Release/RustDesk.app"
rm -rf "$APP"
./build.py --flutter --hwcodec --unix-file-copy-paste --screencapturekit
[[ -d "$APP" ]] || fail "RustDesk.app wurde nicht gebaut."

# build.py kopiert `service` erst nach dem Signieren durch Xcode ins Bundle und bricht damit das Siegel.
step "App ad-hoc signieren und prüfen"
codesign --force --sign - "$APP/Contents/MacOS/service"
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
codesign -dv --verbose=2 "$APP" 2>&1 | grep -E "Identifier|Signature|CodeDirectory"

step "DMG"
OUT="$REPO/dist/mac-arm64"
DMG="$OUT/intermac-fernwartung-$VERSION-$UMGEBUNG-arm64.dmg"
mkdir -p "$OUT"
rm -f "$DMG"
# RustDesk.app behält seinen Dateinamen: src/platform/macos.rs erwartet /Applications/RustDesk.app.
create-dmg --volname "Intermac Fernwartung" --volicon flutter/macos/Runner/AppIcon.icns --icon "RustDesk.app" 200 190 \
  --hide-extension "RustDesk.app" --window-size 800 400 --app-drop-link 600 185 "$DMG" "$APP"

step "Signatur und Architektur in der DMG prüfen"
MNT="$(mktemp -d)"
hdiutil attach "$DMG" -nobrowse -readonly -mountpoint "$MNT"
trap 'hdiutil detach "$MNT" -quiet || true' EXIT
codesign --verify --deep --strict --verbose=2 "$MNT/RustDesk.app"
codesign -dv "$MNT/RustDesk.app" 2>&1 | grep -E "Signature|Format"
for binary in MacOS/RustDesk MacOS/service Frameworks/liblibrustdesk.dylib; do
  archs="$(lipo -archs "$MNT/RustDesk.app/Contents/$binary")"
  echo "$binary: $archs"
  [[ "$archs" == arm64 ]] || fail "$binary ist nicht arm64."
done

step "Fertig: $DMG (Commit ${COMMIT:0:9})"
shasum -a 256 "$DMG"
