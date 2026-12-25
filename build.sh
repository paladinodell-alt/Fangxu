#!/bin/zsh
set -euo pipefail
ROOT_DIR="${0:A:h}"
cd "$ROOT_DIR"
DIST_DIR="${FANGXU_PUBLIC_DIST:-$ROOT_DIR/../公开版构建结果}"
mkdir -p "$DIST_DIR"
DIST_DIR="${DIST_DIR:A}"
BUILD_DIR="$(mktemp -d "$DIST_DIR/.build.XXXXXX")"
trap 'rm -rf -- "$BUILD_DIR"' EXIT
SDK="$(xcrun --show-sdk-path)"
TARGET="arm64-apple-macos15.0"
typeset -a island host common
common=(-D FANGXU_PUBLIC -j 2 -O -target "$TARGET" -sdk "$SDK" -module-cache-path "$BUILD_DIR/ModuleCache")
while IFS= read -r f; do
  [[ "$f" == Sources/*.swift && "$f" != *..* && -f "$f" && ! -L "$f" ]] || exit 2
  if [[ "$f" == Sources/IslandKit/* ]]; then island+=("$f"); else host+=("$f"); fi
done < public/sources.txt
diff -u public/sources.txt <(find Sources -type f -name '*.swift' | LC_ALL=C sort)
echo "IslandKit: ${#island[@]} Host: ${#host[@]}"
swiftc "${common[@]}" -parse-as-library -emit-module -emit-module-path "$BUILD_DIR/IslandKit.swiftmodule" -emit-library -static -module-name IslandKit -o "$BUILD_DIR/libIslandKit.a" "${island[@]}"
APP="$BUILD_DIR/方序公开测试版.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc "${common[@]}" -I "$BUILD_DIR" -L "$BUILD_DIR" -lIslandKit -framework AppKit -framework ApplicationServices -framework Carbon -framework Combine -framework CryptoKit -framework IOKit -framework Intents -framework ServiceManagement -framework SwiftUI -framework UniformTypeIdentifiers -framework Security -lIOReport -framework UserNotifications -lsqlite3 -o "$APP/Contents/MacOS/FangxuPublic" "${host[@]}"
cp Resources/Info.plist "$APP/Contents/"
printf 'APPL????' > "$APP/Contents/PkgInfo"
while IFS= read -r f; do
  [[ "$f" == Resources/* && "$f" != *..* && -f "$f" && ! -L "$f" ]] || exit 2
  [[ ! -e "$APP/Contents/Resources/${f:t}" ]] || exit 2
  cp "$f" "$APP/Contents/Resources/${f:t}"
done < public/resources.txt
# Internal test-only build. No developer certificate/private key embedded.
codesign --force --sign - --identifier local.fangxu.publicbeta "$APP"
codesign --verify --strict --deep "$APP"
OUT="$DIST_DIR/方序公开测试版.app"
[[ ! -e "$OUT" ]] || { echo "Existing candidate: use a fresh FANGXU_PUBLIC_DIST for a new build"; exit 2; }
mv "$APP" "$OUT"
echo "LOCAL TEST ONLY: $OUT"
