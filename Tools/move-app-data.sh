#!/bin/bash
# Moves the app's data folder, and its settings with it, to a new name. Written for the rename from
# Claude Usage to Quota Finch (Mark, 28 September 2026): install.sh runs it forwards, and a rollback runs it
# with the names swapped.
#
#   Tools/move-app-data.sh FROM_DIR TO_DIR FROM_DOMAIN TO_DOMAIN
#
# The data folder holds history, which cannot be rebuilt, so this never merges: when both folders exist it
# refuses and changes nothing. The settings travel with the folder. They are copied only in the run that moves
# it, and replace whatever TO_DOMAIN held, so a retry after a failed move copies them afresh, and a run after
# the move leaves settings chosen since then alone. A domain is a name such as dev.markma.quota-finch, or an
# absolute path without ".plist"; the tests use paths to stay out of ~/Library/Preferences.

set -euo pipefail

refuse() {
  echo "move-app-data: $1" >&2
  exit 1
}

if [ "$#" -ne 4 ]; then
  echo "usage: $0 FROM_DIR TO_DIR FROM_DOMAIN TO_DOMAIN" >&2
  exit 2
fi
FROM_DIR="$1"
TO_DIR="$2"
FROM_DOMAIN="$3"
TO_DOMAIN="$4"

# The app needs real folders. mv would move a link rather than what it points at, and -e below treats a
# dangling link as absent.
for path in "$FROM_DIR" "$TO_DIR"; do
  if [ -L "$path" ] || { [ -e "$path" ] && [ ! -d "$path" ]; }; then
    refuse "$path is a link or not a folder; changed nothing"
  fi
done

if [ -e "$FROM_DIR" ] && [ -e "$TO_DIR" ]; then
  refuse "both $FROM_DIR and $TO_DIR exist; changed nothing. Keep one by hand, then run this again."
fi
if [ ! -e "$FROM_DIR" ]; then
  echo "move-app-data: no $FROM_DIR; nothing to move"
  exit 0
fi

# defaults reads a missing domain and an unreadable one the same way (exit 1), and exports both, and an empty
# one, as an empty dictionary with exit 0 (measured 30 Sep 2026). So an unreadable file is found by looking for
# it, on both sides, and "has settings" means the export holds a key.
plist_of() {
  case "$1" in
    /*) echo "$1.plist" ;;
    *) echo "$HOME/Library/Preferences/$1.plist" ;;
  esac
}
refuse_if_unreadable() {
  if ! defaults read "$1" >/dev/null 2>&1 && [ -e "$(plist_of "$1")" ]; then
    refuse "cannot read the settings in $(plist_of "$1"); changed nothing"
  fi
}
# Always used as x="$(export_of …)", so a failure stops the script under set -e even without the message; the
# message says which domain it was.
export_of() {
  defaults export "$1" - || refuse "could not read the settings in $1; changed nothing"
}

refuse_if_unreadable "$FROM_DOMAIN"
refuse_if_unreadable "$TO_DOMAIN"
settings="$(export_of "$FROM_DOMAIN")"

# Settings before the folder, so a failed copy leaves the data where it was. defaults import merges into what is
# there, so the target is cleared first and checked; and it exits 0 even when it cannot write (both measured
# 30 Sep 2026), so the result is compared.
defaults delete "$TO_DOMAIN" >/dev/null 2>&1 || true
cleared="$(export_of "$TO_DOMAIN")"
case "$cleared" in
  *"<key>"*) refuse "could not clear the settings in $TO_DOMAIN; moved nothing" ;;
esac
case "$settings" in
  *"<key>"*)
    printf '%s\n' "$settings" | defaults import "$TO_DOMAIN" - || refuse "could not copy the settings to $TO_DOMAIN; moved nothing"
    copied="$(export_of "$TO_DOMAIN")"
    if [ "$copied" != "$settings" ]; then
      refuse "could not copy the settings to $TO_DOMAIN; moved nothing"
    fi
    echo "move-app-data: copied settings $FROM_DOMAIN -> $TO_DOMAIN"
    ;;
esac

if ! mv "$FROM_DIR" "$TO_DIR"; then
  refuse "could not move $FROM_DIR; the data is where it was. Running this again copies the settings afresh."
fi
echo "move-app-data: moved $FROM_DIR -> $TO_DIR"
