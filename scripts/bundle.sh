#!/usr/bin/env bash
# bundle.sh [dev|perf|stable] [out.app]: builds Zag and wraps it as a macOS
# .app bundle, then prints the bundle path.
#   dev     "Zag Dev", dev.hkay.ze.dev, at zig-out/Zag Dev.app. Runs in the
#           background (LSUIElement); start it with scripts/dev.sh.
#           ZE_DEBUG=1 builds in debug mode for full panic stack traces.
#   perf    "Zag Perf", dev.hkay.ze.perf, at zig-out/Zag Perf.app: release build
#           with the self-driving benchmark compiled in (scripts/bench.sh).
#   stable  "Zag", dev.hkay.ze, at zig-out/Zag.app.
#
# Environment:
#   CODESIGN_IDENTITY  Signing identity name, or "-" for ad-hoc signing.
#                      Defaults to "Vesper Self-Signed" when present in the
#                      keychain, otherwise "-" for local source builds.
#   ZE_VERSION         Short version string (default: 0.1.0).
#   ZIG                Zig compiler command (default: zig).
set -eu
cd "$(dirname "$0")/.."
flavor=${1:-dev}
case $flavor in
  dev) name="Zag Dev" id=dev.hkay.ze.dev ui="<key>LSUIElement</key><true/>" ;;
  perf) name="Zag Perf" id=dev.hkay.ze.perf ui="<key>LSUIElement</key><true/>" ;;
  stable) name=Zag id=dev.hkay.ze ui="" ;;
  *) echo "bundle.sh: dev, perf or stable, not $flavor" >&2; exit 1 ;;
esac
app=${2:-"zig-out/$name.app"}
zig_cmd=${ZIG:-zig}
version=${ZE_VERSION:-0.1.0}
build_ver=$(git rev-parse --short=9 HEAD 2>/dev/null || printf '%s' "$version")
if [ "$flavor" = dev ] && [ "${ZE_DEBUG:-}" = 1 ]; then "$zig_cmd" build
elif [ "$flavor" = perf ]; then "$zig_cmd" build --release -Dbench=true
else "$zig_cmd" build --release; fi
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp zig-out/bin/zag "$app/Contents/MacOS/zag"
# The icon. actool also writes a 1.9 MB Assets.car for macOS 26's glass
# modes; Zag ships only the 37 KB AppIcon.icns (up to 256 px), which every
# macOS shows in the same shape.
icon_sha=$(set -o pipefail; find "$PWD/AppIcon.icon" -type f -exec shasum -a 256 {} + | LC_ALL=C sort | shasum -a 256 | awk '{print $1}')
icon_cache="zig-out/.icon-cache/$icon_sha"
if [ ! -f "$icon_cache/AppIcon.icns" ]; then
  icon=$(mktemp -d)
  xcrun actool "$PWD/AppIcon.icon" --compile "$icon" --app-icon AppIcon \
    --platform macosx --minimum-deployment-target 15.0 \
    --output-partial-info-plist /dev/null >/dev/null
  mkdir -p "zig-out/.icon-cache"
  mv "$icon" "$icon_cache" 2>/dev/null || rm -rf "$icon"
fi
cp "$icon_cache/AppIcon.icns" "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$id</string>
  <key>CFBundleName</key><string>$name</string>
  <key>CFBundleDisplayName</key><string>$name</string>
  <key>CFBundleExecutable</key><string>zag</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$build_ver</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSHumanReadableCopyright</key><string>Copyright © 2026 Harsha Kotcherlakota. MIT License.</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  $ui
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeRole</key><string>Editor</string>
      <key>LSItemContentTypes</key>
      <array><string>public.text</string><string>public.data</string><string>public.folder</string></array>
    </dict>
    <dict>
      <key>CFBundleTypeRole</key><string>Editor</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <!-- Claim exact text, source, config and diff types so Launch Services
           ranks Zag alongside dedicated editors when no default is set. -->
      <key>LSItemContentTypes</key>
      <array>
        <string>public.plain-text</string><string>public.source-code</string>
        <string>public.script</string><string>public.shell-script</string>
        <string>public.patch-file</string><string>public.json</string>
        <string>public.xml</string><string>public.yaml</string>
        <string>public.toml</string><string>public.css</string>
        <string>net.daringfireball.markdown</string><string>public.markdown</string>
      </array>
    </dict>
    <dict>
      <key>CFBundleTypeRole</key><string>Editor</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <!-- Finder's Open With lists apps that claim a file's extension by name
           for files that macOS has no type for (.env.local, foo.env, build.zig);
           the public.data claim above covers none of them. -->
      <key>CFBundleTypeExtensions</key>
      <array>
        <string>env</string><string>envrc</string><string>local</string><string>example</string>
        <string>sample</string><string>template</string><string>dist</string><string>development</string>
        <string>production</string><string>staging</string><string>test</string><string>zig</string>
        <string>zon</string><string>rs</string><string>go</string><string>mod</string>
        <string>sum</string><string>toml</string><string>lock</string><string>conf</string>
        <string>cfg</string><string>ini</string><string>ts</string><string>tsx</string>
        <string>mts</string><string>cts</string><string>jsx</string><string>mjs</string>
        <string>cjs</string><string>vue</string><string>svelte</string><string>astro</string>
        <string>kt</string><string>kts</string><string>lua</string><string>nix</string>
        <string>nu</string><string>fish</string><string>ex</string><string>exs</string>
        <string>dart</string><string>scala</string><string>sol</string><string>gleam</string>
        <string>hcl</string><string>tf</string><string>tfvars</string><string>graphql</string>
        <string>gql</string><string>proto</string><string>jsonc</string><string>json5</string>
        <string>jsonl</string><string>mdx</string><string>gradle</string><string>properties</string>
        <string>editorconfig</string><string>gitignore</string><string>gitattributes</string>
        <string>dockerignore</string><string>npmrc</string><string>log</string>
        <string>c</string><string>h</string><string>cc</string><string>cpp</string>
        <string>cxx</string><string>hpp</string><string>m</string><string>mm</string>
        <string>swift</string><string>py</string><string>rb</string><string>sh</string>
        <string>zsh</string><string>bash</string><string>diff</string><string>patch</string>
        <string>md</string><string>markdown</string><string>txt</string><string>js</string>
        <string>json</string><string>yaml</string><string>yml</string><string>xml</string>
        <string>css</string><string>scss</string><string>sql</string><string>bashrc</string>
        <string>bash_profile</string><string>zshrc</string><string>zprofile</string><string>zshenv</string>
        <string>profile</string><string>gitconfig</string><string>gitmodules</string><string>dockerfile</string>
        <string>makefile</string>
      </array>
    </dict>
  </array>
</dict>
</plist>
EOF
if [ -n "${CODESIGN_IDENTITY:-}" ]; then
  sign_id=$CODESIGN_IDENTITY
elif security find-identity -v -p codesigning 2>/dev/null | grep -Fq '"Vesper Self-Signed"'; then
  sign_id="Vesper Self-Signed"
else
  sign_id="-"
fi
case $sign_id in
  "Developer ID Application:"*)
    codesign --force --options runtime --timestamp --sign "$sign_id" "$app" ;;
  *)
    codesign --force --sign "$sign_id" "$app" ;;
esac
echo "$app"
