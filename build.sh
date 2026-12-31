#!/bin/bash
# Compiles the executable and the app icon, and wraps both in a .app bundle.
#
# Output goes to build.noindex/ — Spotlight skips any directory ending in
# `.noindex`, which stops the build copy showing up as a second "Quota Finch"
# alongside the installed one.
#
# Sourcing this file defines the functions and runs nothing: `main` runs only when the file is executed, the same
# guard as install.sh. BuildScriptTests sources it to test each decision without a build.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

trim() {
  sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

# Prints the signing identity. It comes from SIGN_IDENTITY, else from the first line of .sign-identity.local that is
# not blank or a comment. That file is git-ignored, so no identity or email address is written in the repository.
#
# The identity must be STABLE. This is load-bearing, not cosmetic. An ad hoc signature (`--sign -`) derives its
# identity from a hash of the binary, so every rebuild was a DIFFERENT identity as far as the keychain was concerned.
# The ACL entry created by clicking "Always Allow" is bound to that identity, so each rebuild silently invalidated it
# and macOS asked again. Eight rebuilds in a day is what produced the prompt storm in POST-MORTEM.md Failure 3, which
# looked like the app ignoring "Always Allow" when the grant was simply being thrown away each time.
#
# A certificate lasts a year. When it is renewed the identity changes, so expect ONE further keychain prompt after
# renewal. That is the grant being re-established, not a regression.
resolve_sign_identity() {
  local file="${SIGN_IDENTITY_FILE:-$ROOT/.sign-identity.local}"
  local identity
  if ! identity="$(printf '%s' "${SIGN_IDENTITY:-}" | trim)"; then
    echo "build: could not read SIGN_IDENTITY" >&2
    return 1
  fi
  if [ -z "$identity" ] && [ -e "$file" ]; then
    # awk, not `read`: a file without a final newline still gives its line. The carriage return goes first, so a
    # line holding only "\r" counts as blank (Codex code review F5). Checked explicitly, because errexit is off
    # inside the command substitution that calls this function (Codex code review F6).
    if ! identity="$(awk '{ sub(/\r$/, "") } NF && $1 !~ /^#/ { print; exit }' "$file" | trim)"; then
      echo "build: cannot read $file" >&2
      return 1
    fi
  fi
  if [ -z "$identity" ]; then
    echo "build: no signing identity. Set SIGN_IDENTITY, or put the identity on the first line of .sign-identity.local. List identities with: security find-identity -v -p codesigning" >&2
    return 1
  fi
  if [ "$identity" = "-" ]; then
    echo "build: refusing ad hoc signing (identity \"-\"). An ad hoc signature changes on every build and resets keychain access (POST-MORTEM.md, failure 3)." >&2
    return 1
  fi
  printf '%s\n' "$identity"
}

# CFBundleVersion must be a whole number: the About pane shows it as the build (AboutView.swift:30).
check_build_number() {
  if [[ "${1-}" =~ ^[0-9]+$ ]]; then
    return 0
  fi
  echo "build: APP_BUILD must be a whole number, got \"${1-}\"" >&2
  return 1
}

# CFBundleShortVersionString: one to three dot-separated whole numbers. The value goes into both plists as raw XML,
# so anything else could break them (Codex code review F7).
check_app_version() {
  if [[ "${1-}" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
    return 0
  fi
  echo "build: APP_VERSION must be one to three dot-separated whole numbers, got \"${1-}\"" >&2
  return 1
}

# One flag per line. The hardened runtime is always on, so every build runs as a notarised release will.
# A secure timestamp needs Apple's server, so only a release asks for one (SIGN_TIMESTAMP=1) and an offline build
# still signs.
codesign_flags() {
  printf '%s\n' --force --options runtime || return 1
  if [ "${SIGN_TIMESTAMP:-}" = 1 ]; then
    echo --timestamp
  else
    echo --timestamp=none
  fi
}

# Fails if any file holds a home path or an email address. Run after strip and before codesign: the signature itself
# carries the certificate's email address.
#
# grep reads the raw bytes (-a, LC_ALL=C). Two earlier forms missed leaks. `strings - | grep -q` under pipefail: grep
# exits on the first match, strings dies of SIGPIPE, and the pipe returns 141, which reads as "no match" (measured
# 1 Dec 2026 on the unstripped quota-finch: all 213 home paths missed; Hydrogen, plan review F1). And `strings -` itself
# cuts a printable run at about 1,000 bytes, so a leak after a long run never reached its output (Codex code review F1).
# grep exits 1 for no match and 2 for an error; an error stops the build (Codex code review F2).
assert_no_leaks() {
  if [ "$#" -eq 0 ]; then
    echo "build: assert_no_leaks needs at least one file" >&2
    return 1
  fi
  local f
  for f in "$@"; do
    if [ ! -f "$f" ] || [ ! -r "$f" ]; then
      echo "build: cannot read $f" >&2
      return 1
    fi
  done
  local leaked=0 status
  for f in "$@"; do
    if LC_ALL=C grep -a -q '/Users/' "$f"; then
      echo "build: $f contains a home path" >&2
      leaked=1
    else
      status=$?
      if [ "$status" -ne 1 ]; then
        echo "build: cannot scan $f for home paths (grep exit $status)" >&2
        return 1
      fi
    fi
    if LC_ALL=C grep -a -E -q '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}' "$f"; then
      echo "build: $f contains an email address" >&2
      leaked=1
    else
      status=$?
      if [ "$status" -ne 1 ]; then
        echo "build: cannot scan $f for email addresses (grep exit $status)" >&2
        return 1
      fi
    fi
  done
  [ "$leaked" -eq 0 ]
}

# Succeeds when `codesign -dvv` output shows the hardened-runtime bit (0x10000) in the CodeDirectory flags. The bit is
# read from the number: matching the text "(runtime)" anywhere would pass a bundle whose path holds it (Codex code
# re-review F3).
signature_has_runtime() {
  local pattern='CodeDirectory v=[^ ]+ size=[0-9]+ flags=(0x[0-9a-fA-F]+)'
  [[ "${1-}" =~ $pattern ]] || return 1
  (( ${BASH_REMATCH[1]} & 0x10000 ))
}

main() {
  OUT="$ROOT/build.noindex"
  APP="$OUT/Quota Finch.app"

  # Checked before the compile, so a bad input stops the build at once.
  APP_VERSION="${APP_VERSION:-1.0}"
  APP_BUILD="${APP_BUILD:-1}"
  check_app_version "$APP_VERSION"
  check_build_number "$APP_BUILD"
  IDENTITY="$(resolve_sign_identity)"
  # Captured first, so a failing producer stops the build here: a process substitution would lose its exit status
  # and could leave a partial flag list (Codex code review F3).
  FLAG_LINES="$(codesign_flags)"
  FLAGS=()
  while IFS= read -r flag; do FLAGS+=("$flag"); done <<< "$FLAG_LINES"

  cd "$ROOT"
  swift build -c release

  BINARY="$(swift build -c release --show-bin-path)/quota-finch"
  [ -x "$BINARY" ] || { echo "build: binary missing at $BINARY" >&2; exit 1; }

  RENDERER="$(swift build -c release --show-bin-path)/usage-bar-renderer"
  [ -x "$RENDERER" ] || { echo "build: renderer binary missing at $RENDERER" >&2; exit 1; }

  HELPER_BINARY="$(swift build -c release --show-bin-path)/claude-desktop-helper"
  [ -x "$HELPER_BINARY" ] || { echo "build: helper binary missing at $HELPER_BINARY" >&2; exit 1; }

  rm -rf "$APP"
  mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
  cp "$BINARY" "$APP/Contents/MacOS/quota-finch"

  # Nested helper application bundle
  HELPER_APP="$APP/Contents/Helpers/ClaudeDesktopHelper.app"
  mkdir -p "$HELPER_APP/Contents/MacOS"
  cp "$HELPER_BINARY" "$HELPER_APP/Contents/MacOS/claude-desktop-helper"

  # macOS gates the new design — Liquid Glass popovers, glass button bezels — on the linked SDK
  # version recorded in LC_BUILD_VERSION. When an executable records the deployment target (14.0),
  # AppKit draws in the legacy look and the `.glass` bezel renders as a plain button.
  #
  # `linkedSDK` in `Package.swift` makes the link record the selected SDK (measured 23 Sep 2026,
  # `scratch/sdk-link-time-2026-09-23/MEASUREMENTS.md`), and this check fails the build before
  # `codesign` if any executable, in any architecture slice, records anything else.
  SDK_VERSION="$(xcrun --show-sdk-version)"
  for EXE in "$APP/Contents/MacOS/quota-finch" "$HELPER_APP/Contents/MacOS/claude-desktop-helper" "$RENDERER"; do
    # Assigned on its own line so that a failing lipo stops the build under set -e;
    # inside the for list, a failed command substitution gives an empty loop and silently skips the check.
    ARCHS="$(lipo -archs "$EXE")"
    for ARCH in $ARCHS; do
      LINKED="$(otool -arch "$ARCH" -l "$EXE" | awk '$1=="cmd"{f=($2=="LC_BUILD_VERSION")} f&&$1=="sdk"{print $2}')"
      [ "$LINKED" = "$SDK_VERSION" ] || { echo "build: $EXE ($ARCH) records sdk ${LINKED:-none}, expected $SDK_VERSION — see linkedSDK in Package.swift" >&2; exit 1; }
    done
  done

  # The debug symbols hold the build machine's home path: `strings -` found it 213 times in quota-finch and 221 times
  # in claude-desktop-helper, and none after `strip -S -x` (1 Dec 2026, Neon's design review F1). Stripped before the
  # leak check, and both before signing, because strip changes the bytes a signature covers.
  xcrun strip -S -x "$APP/Contents/MacOS/quota-finch" "$HELPER_APP/Contents/MacOS/claude-desktop-helper" ||
    { echo "build: strip failed" >&2; exit 1; }
  assert_no_leaks "$APP/Contents/MacOS/quota-finch" "$HELPER_APP/Contents/MacOS/claude-desktop-helper"

  cat > "$HELPER_APP/Contents/Info.plist" <<HELPER_PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>claude-desktop-helper</string>
  <key>CFBundleIdentifier</key><string>dev.markma.quota-finch</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$APP_VERSION</string>
  <key>CFBundleVersion</key><string>$APP_BUILD</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
HELPER_PLIST

  # The app icon is an Icon Composer file, compiled by actool (21 Nov 2026). macOS 26 draws a hand-made .icns
  # alone as a flat picture inside the system's own tile; Assets.car carries the Liquid Glass layers, and the
  # AppIcon.icns actool writes beside it is the flat fallback for systems before macOS 26. Two checks, because
  # actool has two failure shapes: it exits 1 on a broken document, and exits 0 with no output when --app-icon
  # does not match the folder's name (scratch/quill-icon-2026-11-21/ASTRA-PLAN-CONFIRM.md). Neither check sees
  # an icon that compiles but draws blank: look at the built icon after an edit to the .icon file.
  ICON_STATUS=0
  xcrun actool "$ROOT/Resources/AppIcon.icon" --compile "$APP/Contents/Resources" \
    --platform macosx --target-device mac --minimum-deployment-target 14.0 \
    --app-icon AppIcon --output-partial-info-plist "$OUT/icon-partial.plist" --errors --warnings >"$OUT/actool.log" 2>&1 || ICON_STATUS=$?
  if [ "$ICON_STATUS" -ne 0 ] || [ ! -s "$APP/Contents/Resources/Assets.car" ] || [ ! -s "$APP/Contents/Resources/AppIcon.icns" ]; then
    cat "$OUT/actool.log" >&2
    echo "build: the app icon did not compile (actool exit $ICON_STATUS); it needs Xcode 26 or later" >&2
    exit 1
  fi

  # The licences travel inside the app: ours, and zstd's for the vendored CZstd sources.
  cp "$ROOT/LICENSE" "$APP/Contents/Resources/LICENSE" ||
    { echo "build: could not copy LICENSE into the app" >&2; exit 1; }
  cp "$ROOT/Sources/CZstd/LICENSE" "$APP/Contents/Resources/CZstd-LICENSE" ||
    { echo "build: could not copy the zstd licence into the app" >&2; exit 1; }

  # LSEnvironment: the system allocator keeps no freed large blocks. The Tokens read frees about 250 MB of large line
  # buffers, and the allocator kept them: 346 MiB footprint with 37 MiB live after the first read, 51 MiB with this set
  # and four files at once (16 Nov, scratch/tokens-speed-memory-2026-11-16). The ledger reads four at once only when this
  # arrives (TokenLedger.fileWidth). Not on the helper: it never reads the token logs.
  #
  # NSAppTransportSecurity: plain http to 127.0.0.1 only, for the agy child the app starts, which serves plain http
  # only from agy 1.5.32 (plan 2026-12-17-agy-child-plain-http.md). Apple: "In iOS 17, iPadOS 17, and macOS 14, ATS no
  # longer allows connections to IP addresses by default" (NSAllowsLocalNetworking). Measured 17 Dec on macOS 27.2.1
  # (scratch/ats-loopback-exception-2026-12-17/probe/result-2026-12-17-https.txt): ATS refuses plain http to 192.0.2.1
  # and lets 127.0.0.1 through with or without this key. macOS 14 to 26 are not measured, so the key covers them. One
  # address, not NSAllowsLocalNetworking, which opens every IP address, .local name and unqualified name. Not on the
  # helper: it makes no loopback request.
  cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>quota-finch</string>
  <key>CFBundleIdentifier</key><string>dev.markma.quota-finch</string>
  <key>CFBundleName</key><string>Quota Finch</string>
  <key>CFBundleDisplayName</key><string>Quota Finch</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$APP_VERSION</string>
  <key>CFBundleVersion</key><string>$APP_BUILD</string>
  <key>NSHumanReadableCopyright</key><string>© 2026 Mark Ma</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>LSEnvironment</key><dict><key>MallocLargeCache</key><string>0</string></dict>
  <key>NSAppTransportSecurity</key><dict><key>NSExceptionDomains</key><dict><key>127.0.0.1</key><dict><key>NSExceptionAllowsInsecureHTTPLoads</key><true/></dict></dict></dict>
</dict>
</plist>
PLIST

  # Sign nested helper app first
  if ! codesign "${FLAGS[@]}" --sign "$IDENTITY" "$HELPER_APP"; then
    echo "build: helper signing failed with identity '$IDENTITY'" >&2
    exit 1
  fi

  # Sign outer bundle
  # Failing loudly is deliberate. An unsigned or ad-hoc bundle still runs, so a silent
  # fallback would reintroduce the prompt storm while the build reported success —
  # exactly the shape of every failure in POST-MORTEM.md.
  if ! codesign "${FLAGS[@]}" --sign "$IDENTITY" "$APP"; then
    echo "build: signing failed with identity '$IDENTITY'" >&2
    echo "build: available identities —" >&2
    security find-identity -v -p codesigning >&2
    exit 1
  fi

  # Verify nested and outer seals
  if ! codesign --verify --deep --strict "$APP"; then
    echo "build: outer bundle verification failed" >&2
    exit 1
  fi

  if ! codesign --verify --strict "$HELPER_APP"; then
    echo "build: helper bundle verification failed" >&2
    exit 1
  fi

  # Both signatures must carry the hardened runtime. The flags above ask for it; this reads what was signed.
  for BUNDLE in "$HELPER_APP" "$APP"; do
    SIGNATURE="$(codesign -dvv "$BUNDLE" 2>&1)"
    if ! signature_has_runtime "$SIGNATURE"; then
      echo "build: $BUNDLE is signed without the hardened runtime" >&2
      exit 1
    fi
  done

  # Verify designated requirements match between nested helper and outer bundle. Each is read on its own line, so a
  # failed read stops the build, and an empty requirement is refused: two empty streams would compare equal (Codex
  # code review F3).
  HELPER_DR="$(codesign -d -r- "$HELPER_APP" 2>&1 | grep designated)"
  APP_DR="$(codesign -d -r- "$APP" 2>&1 | grep designated)"
  if [ -z "$HELPER_DR" ] || [ "$HELPER_DR" != "$APP_DR" ]; then
    echo "build: helper and outer designated requirements do not match" >&2
    exit 1
  fi

  echo "built $APP"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
