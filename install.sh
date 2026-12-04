#!/bin/bash
# Builds, installs to ~/Applications, and starts the app, which adds itself to Login Items on its first run.
#
# Sourcing this file defines its functions and runs nothing; only executing it runs main. InstallRecoveryTests
# sources it to check the decisions that keep the data safe.

set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LABEL="dev.markma.quota-finch"
DEST="$HOME/Applications/Quota Finch.app"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
NEW_DATA="$HOME/Library/Application Support/$LABEL"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
GUI="gui/$(id -u)"

# The names before the rename to Quota Finch (Mark, 28 September 2026). Only Mark's Mac has an install under
# them. The parts that use them retire it, and can go once no such install remains.
OLD_LABEL="dev.markma.claude-usage-bar"
OLD_PLIST="$HOME/Library/LaunchAgents/$OLD_LABEL.plist"
OLD_DATA="$HOME/Library/Application Support/$OLD_LABEL"

# Asks launchd to unload a job, then prints what it reports: gone, still loaded, or unknown. launchctl print exits
# 113, "Could not find service", for a job that is not loaded, and 0 for one that is (measured 30 Sep 2026).
# bootout returns in about 30 ms, and print can go on finding the job after that. A job whose program takes 3 s to
# exit on SIGTERM was found for 3 s; one whose program ignores SIGTERM was found for 5.3 s (probe.log and
# probe-ignore.log in scratch/install-bootout-race-2026-09-30). A single look straight after bootout stopped a
# reinstall over the running app at 18:29 that day, so a job still found is asked about again, once a second for up
# to 10 s.
unload() {
  local label="$1" status _
  launchctl bootout "$GUI/$label" 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    status=0
    launchctl print "$GUI/$label" >/dev/null 2>&1 || status=$?
    if [ "$status" != 0 ]; then break; fi
    sleep 1
  done
  case "$status" in
    113) echo "gone" ;;
    0) echo "still loaded" ;;
    *) echo "in an unknown state (launchctl print exit $status)" ;;
  esac
}

# Waits up to 10 s for every copy of the app to exit. Returns 0 when none is left, 1 when one still runs, and 2
# when pgrep could not look: it exits 0 on a match and 1 on none, so anything else is not evidence of none.
app_stopped() {
  local status _
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    status=0
    pgrep -f 'MacOS/(quota-finch|claude-usage-bar)' >/dev/null || status=$?
    case "$status" in
      0) sleep 1 ;;
      1) return 0 ;;
      *) return 2 ;;
    esac
  done
  return 1
}

# How to get back to a working app, worked out from what is on disk rather than from how far this run got: an
# earlier attempt may already have moved the data, and starting the old app without it would strand the history.
# Moving the data back is advised only once both jobs are gone and no copy of either app runs, because any of them
# could write to the folder while it moves.
recovery_steps() {
  if [ ! -e "$OLD_DATA" ] && [ -e "$NEW_DATA" ] && [ -f "$OLD_PLIST" ]; then
    local label state problem="" stopped=0
    for label in "$LABEL" "$OLD_LABEL"; do
      state="$(unload "$label")"
      if [ "$state" != gone ]; then
        problem="$label is $state after bootout"
        break
      fi
    done
    if [ -z "$problem" ]; then
      app_stopped || stopped=$?
      case "$stopped" in
        0) ;;
        1) problem="a copy of the app is still running" ;;
        *) problem="pgrep could not check whether a copy of the app is still running" ;;
      esac
    fi
    if [ -n "$problem" ]; then
      echo "install: the data is in $NEW_DATA, but $problem." >&2
      echo "install: do not move the data or start Claude Usage until 'launchctl print $GUI/$LABEL' and 'launchctl print $GUI/$OLD_LABEL' both cannot find the service, and no quota-finch or claude-usage-bar process is left." >&2
      return 0
    fi
    echo "install: the data is in $NEW_DATA. To go back to Claude Usage, move it back, and only if that succeeds, start it:" >&2
    echo "  \"$ROOT/Tools/move-app-data.sh\" \"$NEW_DATA\" \"$OLD_DATA\" $LABEL $OLD_LABEL" >&2
    echo "  launchctl bootstrap $GUI \"$OLD_PLIST\"" >&2
  elif [ -f "$OLD_PLIST" ]; then
    echo "install: the data has not moved. To start Claude Usage again: launchctl bootstrap $GUI \"$OLD_PLIST\"" >&2
  else
    echo "install: fix the error above and run ./install.sh again." >&2
  fi
}

stop_here() {
  trap - ERR
  echo "install: $1" >&2
  recovery_steps
  exit 1
}

# Goes on only when launchd says the job is gone: the LaunchAgent restarts the app whenever it exits, so a job still
# loaded could start the old app again while its data folder moves.
ensure_unloaded() {
  local state
  state="$(unload "$1")"
  if [ "$state" != gone ]; then
    stop_here "$1 is $state after bootout, so launchd could start it again; moved nothing"
  fi
}

# Prints the pid of a process whose whole command line is the installed executable, compared as text. pgrep takes a
# regular expression, and the dot in ".app" let "Quota FinchXapp" match too (Sol, F11).
installed_app_pid() {
  local pid
  for pid in $(pgrep -f 'MacOS/quota-finch' || true); do
    if [ "$(ps -o command= -p "$pid" || true)" = "$DEST/Contents/MacOS/quota-finch" ]; then
      echo "$pid"
      return 0
    fi
  done
  return 1
}

# The app is started with open, which returns once the launch is requested. The new app counts as running once the
# installed executable has been seen, and the same pid is still that executable 5 s later, so a launch that fails at
# once never reaches the step that retires the old install.
new_app_running() {
  local pid="" _
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    pid="$(installed_app_pid || true)"
    if [ -n "$pid" ]; then break; fi
    sleep 1
  done
  if [ -z "$pid" ]; then return 1; fi
  sleep 5
  [ "$(ps -o command= -p "$pid" || true)" = "$DEST/Contents/MacOS/quota-finch" ]
}

main() {
  "$ROOT/build.sh"

  # From here the app is stopped, and every failure until the new app runs prints how to get back. The old bundle
  # and LaunchAgent stay in place until then.
  trap 'stop_here "a step failed; see the error above"' ERR

  ensure_unloaded "$LABEL"
  ensure_unloaded "$OLD_LABEL"

  # Matches on the executable path so it also catches copies started by hand and installs from earlier layouts.
  pkill -f 'MacOS/(quota-finch|claude-usage-bar)' 2>/dev/null || true
  local stopped=0
  app_stopped || stopped=$?
  case "$stopped" in
    0) ;;
    1) stop_here "the app was still running 10 s after being asked to stop; moved nothing" ;;
    *) stop_here "could not check whether the app is still running (pgrep failed); moved nothing" ;;
  esac

  "$ROOT/Tools/move-app-data.sh" "$OLD_DATA" "$NEW_DATA" "$OLD_LABEL" "$LABEL"

  mkdir -p "$HOME/Applications"
  rm -rf "$DEST"
  cp -R "$ROOT/build.noindex/Quota Finch.app" "$DEST"

  # Earlier installs started the app from this LaunchAgent; the app now adds itself to Login Items. Removing the plist
  # retires its legacy-agent entry in Login Items within 6 s (probe row 7, 30 Sep 2026).
  rm -f "$PLIST"
  open "$DEST"
  if ! new_app_running; then
    stop_here "the new app did not stay running after it was started"
  fi
  trap - ERR

  # Retire the old install now that the new app is running. A failure here leaves a leftover to delete by hand,
  # not a broken install. The old LaunchAgent would try to start a missing bundle at every login, and
  # LaunchServices keeps a Spotlight entry for a bundle until it is unregistered.
  leftover() { echo "install: could not remove $1; delete it by hand" >&2; }
  rm -f "$OLD_PLIST" || leftover "$OLD_PLIST"
  local bundle old
  for bundle in "$HOME/Applications/Claude Usage.app" "$HOME/Applications/claude-usage-bar.app"; do
    if [ -d "$bundle" ]; then
      "$LSREGISTER" -u "$bundle" 2>/dev/null || true
      rm -rf "$bundle" || leftover "$bundle"
    fi
  done
  for old in "$HOME/Library/HTTPStorages/$OLD_LABEL" "$HOME/Library/Caches/$OLD_LABEL" /tmp/claude-usage-bar.out.log /tmp/claude-usage-bar.err.log; do
    rm -rf "$old" || leftover "$old"
  done

  echo
  echo "installed   $DEST"
  echo "open at login: check Settings → General"
  echo
  echo "macOS will ask once for keychain access — click Always Allow."
  echo "Uninstall with ./uninstall.sh"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
