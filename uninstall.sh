#!/bin/bash
# Removes the login item, any LaunchAgent from older installs, the installed bundle, and caches. Keeps the data
# folder, which holds the app's state, history and log, and says where it is: history cannot be rebuilt
# (Mark, 27 September 2026).
# Leaves the source tree and touches nothing belonging to Claude Code.

set -uo pipefail

# The current label first, then the one from before the rename to Quota Finch (Mark, 28 September 2026).
LABELS=("dev.markma.quota-finch" "dev.markma.claude-usage-bar")
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

for label in "${LABELS[@]}"; do
  launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
done
pkill -f 'MacOS/(quota-finch|claude-usage-bar)' 2>/dev/null || true

# A deleted app's registration stays enabled and points at nothing (probe row 8), so remove it while the app is here.
app="$HOME/Applications/Quota Finch.app/Contents/MacOS/quota-finch"
if [ -x "$app" ]; then
  "$app" --unregister-login-item || echo "uninstall: the login item may remain; remove Quota Finch in System Settings → General → Login Items"
fi

# Unregister before deleting, or LaunchServices keeps serving a Spotlight entry
# for a bundle that is no longer on disk.
for bundle in "$HOME/Applications/Quota Finch.app" "$HOME/Applications/Claude Usage.app" "$HOME/Applications/claude-usage-bar.app"; do
  [ -d "$bundle" ] && "$LSREGISTER" -u "$bundle" 2>/dev/null
  rm -rf "$bundle"
done

for label in "${LABELS[@]}"; do
  rm -f "$HOME/Library/LaunchAgents/$label.plist"
  rm -rf "$HOME/Library/HTTPStorages/$label" "$HOME/Library/Caches/$label"
done
# The data folder's first name, from before it moved to dev.markma.claude-usage-bar.
rm -rf "$HOME/Library/Application Support/claude-usage-bar"
rm -f /tmp/quota-finch.out.log /tmp/quota-finch.err.log /tmp/claude-usage-bar.out.log /tmp/claude-usage-bar.err.log

echo "removed. the keychain entry and Claude Code itself are untouched."
for label in "${LABELS[@]}"; do
  data="$HOME/Library/Application Support/$label"
  if [ -d "$data" ]; then echo "kept your data: $data. Delete that folder to remove it too."; fi
done
