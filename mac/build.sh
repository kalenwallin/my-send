#!/bin/sh
# Builds MySend.app with the mysend command inside, and installs both. Pass --no-install to only build.
set -e
cd "$(dirname "$0")"
app=dist/MySend.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources"
cp Info.plist "$app/Contents/"
cp AppIcon.icns "$app/Contents/Resources/"
target="$(uname -m)-apple-macos14.0"
swiftc -O -swift-version 5 -parse-as-library -target "$target" Shared/*.swift App/*.swift -o "$app/Contents/MacOS/MySend" &
swiftc -O -swift-version 5 -target "$target" Shared/*.swift CLI/main.swift -o "$app/Contents/Helpers/mysend"
wait $! # Fails the build if the app didn't compile.
# A stable identity keeps permissions across rebuilds. "-" signs ad hoc.
# With several certificates, put SIGN_IDENTITY=<hash> in the git-ignored mac/signing.local.
if [ -z "$SIGN_IDENTITY" ] && [ -f signing.local ]; then . ./signing.local; fi
identity=${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')}
codesign --force --options runtime --sign "${identity:--}" "$app/Contents/Helpers/mysend" "$app"
if [ "$1" = "--no-install" ]; then exit; fi
pkill -x MySend || true
# Opening the new copy fails while the old one is still quitting.
while pgrep -xq MySend; do sleep 0.2; done
rm -rf /Applications/MySend.app
cp -R "$app" /Applications/
# Otherwise macOS could open this copy instead.
rm -rf "$app"
open /Applications/MySend.app
bin="$HOME/.local/bin"
mkdir -p "$bin"
ln -sf /Applications/MySend.app/Contents/Helpers/mysend "$bin/mysend"
case ":$PATH:" in *":$bin:"*) ;; *) echo "Add $bin to your PATH to use the mysend command." ;; esac
