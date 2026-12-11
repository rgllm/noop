#!/usr/bin/env bash
# Verifies a signed NOOP .ipa before it is uploaded: every bundle carries the fork's identifiers, the
# same version and build, a distribution signature, and the entitlements its capabilities need.
#
#   .github/fork/verify-ipa.sh NOOP.ipa VERSION BUILD [BUNDLE_ID_PREFIX]
set -euo pipefail

ipa="$1" version="$2" build="$3" prefix="${4:-com.rgllm}"
group="group.${prefix}.noop.staging"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
unzip -q "$ipa" -d "$work"
app="$(find "$work/Payload" -maxdepth 1 -name '*.app' | head -1)"
[ -n "$app" ] || { echo "::error::No .app inside $ipa"; exit 1; }

failures=0
fail() { echo "::error::$1"; failures=$((failures + 1)); }
plist() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Info.plist" 2>/dev/null || true; }

# bundle path | expected bundle id | required entitlement keys
check() {
  local bundle="$1" id="$2"; shift 2
  [ -d "$bundle" ] || { fail "Missing bundle for $id"; return; }
  local name ents signer before="$failures"
  name="$(basename "$bundle")"
  [ "$(plist "$bundle" CFBundleIdentifier)" = "$id" ] || fail "$name bundle id is $(plist "$bundle" CFBundleIdentifier), expected $id"
  [ "$(plist "$bundle" CFBundleShortVersionString)" = "$version" ] || fail "$name version is $(plist "$bundle" CFBundleShortVersionString), expected $version"
  [ "$(plist "$bundle" CFBundleVersion)" = "$build" ] || fail "$name build is $(plist "$bundle" CFBundleVersion), expected $build"
  codesign --verify --strict "$bundle" || fail "$name signature does not verify"
  signer="$(codesign -dvv "$bundle" 2>&1)"
  grep -q '^Authority=Apple Distribution' <<<"$signer" || fail "$name is not signed with an Apple Distribution certificate"
  ents="$(codesign -d --entitlements - --xml "$bundle" 2>/dev/null | plutil -convert json -o - -)"
  grep -q '"get-task-allow":true' <<<"$ents" && fail "$name is debuggable (get-task-allow)"
  grep -q "\"$group\"" <<<"$ents" || fail "$name lacks App Group $group"
  for key in "$@"; do
    grep -q "\"$key\":true" <<<"$ents" || fail "$name lacks entitlement $key"
  done
  [ "$failures" -ne "$before" ] || echo "ok  $name  $id  $version ($build)"
}

check "$app" "$prefix.noop" com.apple.developer.healthkit com.apple.developer.healthkit.background-delivery
check "$app/PlugIns/NOOPWidgets.appex" "$prefix.noop.widgets"
check "$app/Watch/NOOPWatch.app" "$prefix.noop.watch" com.apple.developer.healthkit
check "$app/Watch/NOOPWatch.app/PlugIns/NOOPWatchComplications.appex" "$prefix.noop.watch.complications"

[ "$failures" -eq 0 ] || { echo "::error::$ipa failed $failures check(s); not uploading."; exit 1; }
echo "IPA verified."
