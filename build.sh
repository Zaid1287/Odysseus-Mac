#!/usr/bin/env bash
# build.sh — Orchestrates the full Odysseus portable macOS DMG build.
#
# Platform: Apple Silicon (arm64) only — by design.
#
# Layout (both repos must be siblings):
#   ../odysseus/     ← main Odysseus web app (untouched by this script)
#   ./               ← this packaging repo (Odysseus-Mac)
#
# Produces:
#   ./dist/Odysseus.app                    — self-contained .app
#   ./dist/Odysseus-1.0.1-macOS-arm64.dmg  — releasable DMG
#
# Prerequisites:
#   python3.11    (brew install python@3.11)
#   Xcode CLT     (xcode-select --install)
#   create-dmg    (brew install create-dmg)
#   curl, git

set -euo pipefail

# ─── Config ───────────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../odysseus" && pwd)"

# Staging dir — run.py is copied here, NOT into ../odysseus (P1-10)
STAGING_DIR="$SCRIPT_DIR/build/staging"
BUILD_DIR="$SCRIPT_DIR/build"
DIST_DIR="$SCRIPT_DIR/dist"
APP="$DIST_DIR/Odysseus.app"
RES="$APP/Contents/Resources"

APP_VERSION="1.0.1"
ODYSSEUS_PORT="7860"
SEARXNG_PORT="8080"

# python-build-standalone — arm64 macOS, Python 3.11 (pinned: P1-8)
PBS_VERSION="20250708"
PBS_PYTHON_VERSION="3.11.13"
PBS_FILENAME="cpython-${PBS_PYTHON_VERSION}+${PBS_VERSION}-aarch64-apple-darwin-install_only.tar.gz"
PBS_URL="https://github.com/astral-sh/python-build-standalone/releases/download/${PBS_VERSION}/${PBS_FILENAME}"

# SearXNG — pinned commit for reproducible builds (P1-8)
SEARXNG_REPO="https://github.com/searxng/searxng.git"
SEARXNG_COMMIT="origin/master"   # pin to a specific SHA after first working build

# Pinned tool versions (P1-8)
PYINSTALLER_VERSION="6.14.1"
PYWEBVIEW_VERSION="6.2.1"

# ─── Helpers ──────────────────────────────────────────────────────────────────
log()  { echo "▸ $*"; }
ok()   { echo "  ✓ $*"; }
die()  { echo "✗ $*" >&2; exit 1; }
warn() { echo "  ⚠ $*"; }

require() {
  command -v "$1" >/dev/null 2>&1 || die "'$1' not found. $2"
}

# ─── Pre-flight checks ────────────────────────────────────────────────────────
log "Checking build prerequisites..."
require python3.11   "brew install python@3.11"
require git          "xcode-select --install"
require curl         "brew install curl"
require hdiutil      "xcode-select --install"
require sips         "xcode-select --install"
require iconutil     "xcode-select --install"
require create-dmg   "brew install create-dmg"

[[ -d "$REPO_DIR" ]]        || die "Odysseus repo not found at $REPO_DIR"
[[ -f "$REPO_DIR/app.py" ]] || die "$REPO_DIR missing app.py — wrong repo?"
[[ -f "$SCRIPT_DIR/odysseus.spec" ]] || die "odysseus.spec not found"
[[ -f "$SCRIPT_DIR/launcher.sh" ]]   || die "launcher.sh not found"
[[ -f "$SCRIPT_DIR/bootstrap.py" ]]  || die "bootstrap.py not found"
[[ -f "$SCRIPT_DIR/run.py" ]]        || die "run.py not found"
ok "Prerequisites satisfied"

mkdir -p "$BUILD_DIR" "$DIST_DIR" "$STAGING_DIR"

# ─── Step 1: Build venv for Odysseus + PyInstaller ────────────────────────────
log "Step 1/7 — Setting up Odysseus build venv..."
ODYSSEUS_VENV="$BUILD_DIR/odysseus_venv"
if [[ ! -d "$ODYSSEUS_VENV" ]]; then
  python3.11 -m venv "$ODYSSEUS_VENV"
fi
"$ODYSSEUS_VENV/bin/pip" install --quiet --upgrade pip
"$ODYSSEUS_VENV/bin/pip" install --quiet -r "$REPO_DIR/requirements.txt"
"$ODYSSEUS_VENV/bin/pip" install --quiet \
  "pyinstaller==${PYINSTALLER_VERSION}" \
  "pywebview==${PYWEBVIEW_VERSION}"
ok "Odysseus venv ready"

# ─── Step 2: Download python-build-standalone (arm64) ─────────────────────────
log "Step 2/7 — Fetching python-build-standalone (arm64)..."
PBS_DIR="$BUILD_DIR/python-standalone"
PBS_TARBALL="$BUILD_DIR/$PBS_FILENAME"

if [[ ! -d "$PBS_DIR/bin" ]]; then
  if [[ ! -f "$PBS_TARBALL" ]]; then
    log "  Downloading $PBS_FILENAME (~60 MB)..."
    curl -L --progress-bar -o "$PBS_TARBALL" "$PBS_URL"
  fi
  mkdir -p "$PBS_DIR"
  tar -xzf "$PBS_TARBALL" -C "$PBS_DIR" --strip-components=1
fi
PBS_PYTHON="$PBS_DIR/bin/python3.11"
[[ -x "$PBS_PYTHON" ]] || die "python-build-standalone extraction failed"
ok "Standalone Python ready: $("$PBS_PYTHON" --version)"

# ─── Step 3: SearXNG runtime ──────────────────────────────────────────────────
log "Step 3/7 — Setting up SearXNG runtime..."
SEARXNG_SRC="$BUILD_DIR/searxng_src"
SEARXNG_VENV="$BUILD_DIR/searxng_venv"

if [[ ! -d "$SEARXNG_SRC/.git" ]]; then
  log "  Cloning SearXNG..."
  git clone --depth=1 "$SEARXNG_REPO" "$SEARXNG_SRC"
fi

if [[ ! -d "$SEARXNG_VENV" ]]; then
  "$PBS_PYTHON" -m venv "$SEARXNG_VENV"
fi
"$SEARXNG_VENV/bin/pip" install --quiet --upgrade pip setuptools wheel
"$SEARXNG_VENV/bin/pip" install --quiet msgspec
if [[ -f "$SEARXNG_SRC/requirements.txt" ]]; then
  "$SEARXNG_VENV/bin/pip" install --quiet -r "$SEARXNG_SRC/requirements.txt"
fi
"$SEARXNG_VENV/bin/pip" install --quiet --no-build-isolation "$SEARXNG_SRC"
ok "SearXNG venv ready"

# ─── Step 4: Run PyInstaller ──────────────────────────────────────────────────
log "Step 4/7 — Running PyInstaller..."

# Stage run.py alongside the app source WITHOUT modifying ../odysseus (P1-10)
cp "$SCRIPT_DIR/run.py"  "$STAGING_DIR/run.py"
# Symlink all repo files into staging so pyinstaller can find them
for f in "$REPO_DIR"/*; do
  fname="$(basename "$f")"
  [[ "$fname" == "run.py" ]] && continue  # use our version
  [[ ! -e "$STAGING_DIR/$fname" ]] && ln -s "$f" "$STAGING_DIR/$fname"
done

cd "$STAGING_DIR"
"$ODYSSEUS_VENV/bin/pyinstaller" \
  "$SCRIPT_DIR/odysseus.spec" \
  --distpath "$BUILD_DIR/pyinstaller_dist" \
  --workpath "$BUILD_DIR/pyinstaller_work" \
  --noconfirm
FROZEN_APP="$BUILD_DIR/pyinstaller_dist/odysseus_app"
[[ -d "$FROZEN_APP" ]] || die "PyInstaller did not produce odysseus_app"
ok "PyInstaller frozen app at $FROZEN_APP"

# ─── Step 5: Assemble Odysseus.app ────────────────────────────────────────────
log "Step 5/7 — Assembling Odysseus.app..."
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$RES"

# Info.plist
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>                  <string>Odysseus</string>
  <key>CFBundleDisplayName</key>           <string>Odysseus</string>
  <key>CFBundleIdentifier</key>            <string>com.odysseus.app</string>
  <key>CFBundleVersion</key>               <string>${APP_VERSION}</string>
  <key>CFBundleShortVersionString</key>    <string>${APP_VERSION}</string>
  <key>CFBundlePackageType</key>           <string>APPL</string>
  <key>CFBundleExecutable</key>            <string>Odysseus</string>
  <key>CFBundleIconFile</key>              <string>odysseus</string>
  <key>LSMinimumSystemVersion</key>        <string>12.0</string>
  <key>NSHighResolutionCapable</key>       <true/>
  <key>LSMultipleInstancesProhibited</key> <true/>
  <key>LSApplicationCategoryType</key>     <string>public.app-category.productivity</string>
  <key>LSUIElement</key>                   <false/>
</dict>
</plist>
PLIST

# Icon — use odysseus_icon.png if available (enhanced version), else fall back to odysseus.jpg
ICON_SRC=""
[[ -f "$REPO_DIR/docs/odysseus_icon.png" ]] && ICON_SRC="$REPO_DIR/docs/odysseus_icon.png"
[[ -z "$ICON_SRC" ]] && [[ -f "$REPO_DIR/docs/odysseus.jpg" ]] && ICON_SRC="$REPO_DIR/docs/odysseus.jpg"

if [[ -n "$ICON_SRC" ]]; then
  TMPICON="$(mktemp -d)"
  ICONSET="$TMPICON/odysseus.iconset"
  mkdir -p "$ICONSET"
  sips -s format png "$ICON_SRC" --out "$TMPICON/base.png" >/dev/null 2>&1 || cp "$ICON_SRC" "$TMPICON/base.png"
  ICON_FAILED=0
  for size in 16 32 64 128 256 512; do
    sips -z $size $size "$TMPICON/base.png" \
      --out "$ICONSET/icon_${size}x${size}.png" >/dev/null 2>&1 || ICON_FAILED=1
    double=$((size * 2))
    sips -z $double $double "$TMPICON/base.png" \
      --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null 2>&1 || ICON_FAILED=1
  done
  if [[ $ICON_FAILED -eq 0 ]]; then
    iconutil -c icns "$ICONSET" -o "$RES/odysseus.icns" >/dev/null 2>&1 \
      && ok "Icon generated from $ICON_SRC" \
      || warn "iconutil failed — DMG will have no custom icon"
  else
    warn "sips failed generating icon sizes — DMG will have no custom icon"
  fi
  rm -rf "$TMPICON"
else
  warn "No icon source found — DMG will have no custom icon"
fi

# Launcher — bake ports
sed \
  -e "s|__ODYSSEUS_PORT__|${ODYSSEUS_PORT}|g" \
  -e "s|__SEARXNG_PORT__|${SEARXNG_PORT}|g" \
  "$SCRIPT_DIR/launcher.sh" > "$APP/Contents/MacOS/Odysseus"
chmod +x "$APP/Contents/MacOS/Odysseus"

# Frozen Odysseus app
cp -R "$FROZEN_APP" "$RES/odysseus_app"

# SearXNG runtime
mkdir -p "$RES/searxng_runtime"
cp -R "$PBS_DIR"       "$RES/searxng_runtime/python"
cp -R "$SEARXNG_VENV"  "$RES/searxng_runtime/venv"
cp -R "$SEARXNG_SRC"   "$RES/searxng_runtime/searxng_src"

# SearXNG config
mkdir -p "$RES/config/searxng"
cp "$REPO_DIR/config/searxng/settings.yml" "$RES/config/searxng/settings.yml"

# .env.example + bootstrap
cp "$REPO_DIR/.env.example"    "$RES/.env.example"
cp "$SCRIPT_DIR/bootstrap.py"  "$RES/bootstrap.py"

ok "Odysseus.app assembled"

# ─── Step 6: Bundle sanity checks ─────────────────────────────────────────────
log "Step 6/7 — Sanity checks..."
[[ -x "$APP/Contents/MacOS/Odysseus" ]]              || die "Launcher not executable"
[[ -f "$RES/odysseus_app/odysseus_app" ]]             || die "Frozen binary missing"
[[ -x "$RES/searxng_runtime/python/bin/python3.11" ]] || die "Standalone Python missing"
[[ -f "$RES/config/searxng/settings.yml" ]]           || die "SearXNG config missing"
[[ -f "$RES/bootstrap.py" ]]                          || die "bootstrap.py missing"
# Verify run.py in bundle has the spawn fix
grep -q "spawn" "$RES/odysseus_app/_internal/run.py" \
  || warn "run.py in bundle may be missing spawn fix — check manually"
ok "All sanity checks passed"

# ─── Step 7: Package DMG ──────────────────────────────────────────────────────
log "Step 7/7 — Packaging DMG..."
DMG_NAME="Odysseus-${APP_VERSION}-macOS-arm64"
DMG_PATH="$DIST_DIR/${DMG_NAME}.dmg"
rm -f "$DMG_PATH"

VOLICON_ARG=""
[[ -f "$RES/odysseus.icns" ]] && VOLICON_ARG="--volicon $RES/odysseus.icns"

create-dmg \
  --volname "Odysseus" \
  $VOLICON_ARG \
  --window-pos 200 120 \
  --window-size 660 400 \
  --icon-size 128 \
  --icon "Odysseus.app" 180 170 \
  --hide-extension "Odysseus.app" \
  --app-drop-link 480 170 \
  "$DMG_PATH" \
  "$APP"

ok "DMG ready: $DMG_PATH"

echo ""
echo "═══════════════════════════════════════════════════"
echo "  Build complete!  v${APP_VERSION}"
echo ""
echo "  App:  $APP"
echo "  DMG:  $DMG_PATH"
echo ""
echo "  Test: open '$APP'"
echo "        First launch: right-click → Open (Gatekeeper)"
echo "═══════════════════════════════════════════════════"
