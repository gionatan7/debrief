#!/bin/bash
# Builds the bundled renderer and a self-contained, ad-hoc-signed macOS app.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
MODE="${1:-build}"
BUN="${BUN_BIN:-$(command -v bun)}"
export CLANG_MODULE_CACHE_PATH="$ROOT/build/module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/build/module-cache"
SWIFT_OPTIONS=(--scratch-path "$ROOT/build/swift" --cache-path "$ROOT/build/cache" --config-path "$ROOT/build/config" --security-path "$ROOT/build/security" --disable-sandbox --manifest-cache local -Xswiftc -debug-prefix-map -Xswiftc "$ROOT=/Debrief/app" -Xswiftc -file-prefix-map -Xswiftc "$ROOT=/Debrief/app")

"$BUN" install --cache-dir "$ROOT/build/bun-cache"
"$BUN" scripts/check-public.ts
"$BUN" run check
"$BUN" run build
if [[ "$MODE" == "test" || "$MODE" == "perf" ]]; then
    export DEBRIEF_DATA_DIR="$ROOT/build/TestData"
    mkdir -p "$DEBRIEF_DATA_DIR"
    chmod 700 "$DEBRIEF_DATA_DIR"
    trap 'rm -rf "$DEBRIEF_DATA_DIR"' EXIT
fi
if [[ "$MODE" == "perf" ]]; then
    DEBRIEF_PERF=1 swift test "${SWIFT_OPTIONS[@]}" -c release --filter PerformanceTests
    exit
fi
if [[ "$MODE" == "test" ]]; then
    swift test "${SWIFT_OPTIONS[@]}"
    exit
fi
swift build "${SWIFT_OPTIONS[@]}" -c release
BIN_DIR="$(swift build "${SWIFT_OPTIONS[@]}" -c release --show-bin-path)"
APP="$ROOT/build/Debrief.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Debrief" "$APP/Contents/MacOS/Debrief"
cp "$BIN_DIR/debrief-cli" "$APP/Contents/MacOS/debrief-cli"
/usr/bin/strip -S -x "$APP/Contents/MacOS/Debrief" "$APP/Contents/MacOS/debrief-cli"
mkdir -p "$APP/Contents/Resources/Skills"
rm -rf "$APP/Contents/Resources/Skills/debrief"
cp -R "$ROOT/skills/debrief" "$APP/Contents/Resources/Skills/debrief"
cp -R "$BIN_DIR/Debrief_Debrief.bundle" "$APP/Contents/Resources/"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
rm -f "$APP/Contents/Resources/Assets.car" "$APP/Contents/Resources/Debrief.icns"
xcrun actool "$ROOT/Resources/Debrief.icon" --compile "$APP/Contents/Resources" --platform macosx --minimum-deployment-target 14.0 --app-icon Debrief --output-partial-info-plist "$ROOT/build/Debrief-icon.plist" --errors --warnings --output-format human-readable-text
# actool exits 0 even when compilation fails, so require its output.
test -s "$APP/Contents/Resources/Assets.car"
python3 - "$ROOT/node_modules" "$APP/Contents/Resources/ThirdPartyLicenses.txt" <<'PY'
import json
import pathlib
import sys

modules = pathlib.Path(sys.argv[1])
packages = list(modules.glob("*/package.json")) + list(modules.glob("@*/*/package.json"))
notices = []
for manifest in sorted(packages):
    metadata = json.loads(manifest.read_text())
    for name in ("LICENSE", "LICENSE.md", "LICENSE.txt", "LICENSE-MIT"):
        license_file = manifest.parent / name
        if license_file.is_file():
            notices.append(metadata["name"] + " " + metadata["version"] + "\n\n" + license_file.read_text())
            break
    if metadata["name"] == "typescript":
        third_party = manifest.parent / "ThirdPartyNoticeText.txt"
        if third_party.is_file():
            notices.append("TypeScript third-party notices\n\n" + third_party.read_text())
pathlib.Path(sys.argv[2]).write_text("\n\n".join(notices))
PY
"$BUN" scripts/check-public.ts --bundle "$APP"
codesign --force --sign - "$APP"
printf 'Built %s\n' "$APP"
