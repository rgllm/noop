#!/usr/bin/env bash
# Gives the bundles of an unsigned NOOP archive an ad-hoc signature carrying their entitlements, so
# `xcodebuild -exportArchive` re-signs them for distribution with HealthKit and the App Group intact.
# (An archive built with CODE_SIGNING_ALLOWED=NO has no entitlements, and its export silently drops
# them; signing the archive for real would mint a development certificate on every fresh runner.)
#
# The entitlements are the files XcodeGen generates from project.yml, so upstream changes flow through.
#
#   .github/fork/embed-entitlements.sh path/to/NOOP.xcarchive
set -euo pipefail

archive="${1:?usage: $0 path/to/NOOP.xcarchive}"
root="$(git rev-parse --show-toplevel)"
app="$(find "$archive/Products/Applications" -maxdepth 1 -name '*.app' | head -1)"
[ -n "$app" ] || { echo "::error::No .app in $archive"; exit 1; }
group="$(/usr/libexec/PlistBuddy -c 'Print :AppGroupIdentifier' "$app/Info.plist")"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

sign() { # bundle, entitlements file in the repository
  local bundle="$1" source="$root/$2" ents
  [ -d "$bundle" ] || { echo "::error::Missing bundle $bundle"; exit 1; }
  [ -f "$source" ] || { echo "::error::Missing entitlements $2 (did project.yml move it?)"; exit 1; }
  ents="$work/$(basename "$bundle").plist"
  sed "s/\$(APP_GROUP_ID)/$group/g" "$source" > "$ents"
  if grep -q '\$(' "$ents"; then echo "::error::Unexpanded build setting in $2"; exit 1; fi
  codesign --force --sign - --entitlements "$ents" --generate-entitlement-der "$bundle"
  echo "Embedded $2 in $(basename "$bundle")"
}

# Nested code first (frameworks, resource bundles), then each bundle from the inside out.
codesign --force --deep --sign - "$app"
sign "$app/Watch/NOOPWatch.app/PlugIns/NOOPWatchComplications.appex" NOOPWatchComplications/NOOPWatchComplications.entitlements
sign "$app/Watch/NOOPWatch.app" NOOPWatch/NOOPWatch.entitlements
sign "$app/PlugIns/NOOPWidgets.appex" StrandiOSWidgets/NOOPWidgets.entitlements
sign "$app" StrandiOS/Resources/NOOP.entitlements
codesign --verify --deep --strict "$app"
