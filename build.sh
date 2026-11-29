#!/bin/zsh
# Builds build/HeadPointer.app without an Xcode project.
#   ./build.sh            build + sign
#   ./build.sh run        build, then open the app
#   ./build.sh demo       build, then open with simulated head motion
#   ./build.sh test       build, then run the headless math self-test
set -euo pipefail
cd "$(dirname "$0")"
APP=build/HeadPointer.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
swiftc -swift-version 5 -O -target arm64-apple-macos14.0 \
  -framework CoreMotion -framework AppKit -framework SwiftUI -framework Carbon \
  Sources/*.swift -o "$APP/Contents/MacOS/HeadPointer"
cp Info.plist "$APP/Contents/Info.plist"

# A stable signing identity keeps the Motion permission across rebuilds;
# ad-hoc ("-") works too but macOS may ask again after each build.
IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -nE 's/.*"(Apple Development[^"]*)".*/\1/p' | head -1)}"
codesign --force --sign "${IDENTITY:--}" "$APP" >/dev/null 2>&1 || codesign --force --sign - "$APP"
echo "Built $APP (signed with: ${IDENTITY:-ad-hoc})"

case "${1:-}" in
  run)  open "$APP" ;;
  demo) open "$APP" --args --demo ;;
  test) "$APP/Contents/MacOS/HeadPointer" --selftest ;;
esac
