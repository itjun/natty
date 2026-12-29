#!/usr/bin/env bash
# After a Debug build: install Natty.app (bundle id com.itjun.natty) into /Applications.
# Official Ghostty keeps /Applications/Ghostty.app, bundle id com.mitchellh.ghostty, and ghostty://.
# A previous build of this app that replaced Ghostty (executable "Ghostty", not "ghostty",
# and not signed by Ghostty's team) is removed once stopped. Only when removing that old build, if
# ~/iLearn/backups has an official zip, the official app is unpacked back into /Applications.
set -euo pipefail

APP_NAME="Natty"
APP_BUNDLE="${APP_NAME}.app"
BUNDLE_ID="com.itjun.natty"
LEGACY_DST="/Applications/1Agent.app"
legacy_installed=0
DST="/Applications/$APP_BUNDLE"
OUR_PROCESS="^${DST}/Contents/MacOS/${APP_NAME}( |$)"

GHOSTTY_DST="/Applications/Ghostty.app"
OFFICIAL_TEAM="24VZTF6M5V"
OFFICIAL_BUNDLE_ID="com.mitchellh.ghostty"
IMPERSONATOR_PROCESS="^${GHOSTTY_DST}/Contents/MacOS/Ghostty( |$)"

BACKUP_DIR="$HOME/iLearn/backups"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
restore_official=0

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="${1:-}"
if [[ -z "$SRC" ]]; then
  SRC="$ROOT/build/DerivedData.noindex/Build/Products/Debug/$APP_BUNDLE"
fi

if [[ ! -d "$SRC" ]]; then
  echo "error: built app not found: $SRC" >&2
  exit 1
fi

team_of() {
  codesign -dv "$1" 2>&1 | sed -n 's/^TeamIdentifier=//p'
}

plist_value() {
  /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null || true
}

# 旧名称的应用无法回执。保留正在运行的实例，不能退回普通退出或强制结束。
require_inactive_legacy() {
  if pgrep -af "$1" >/dev/null; then
    echo "error: $2 is running and cannot confirm session preservation; installation stopped" >&2
    return 1
  else
    [[ "$?" == 1 ]]
  fi
}

built_id="$(plist_value "$SRC" CFBundleIdentifier)"
built_name="$(plist_value "$SRC" CFBundleDisplayName)"
if [[ "$built_id" != "$BUNDLE_ID" || "$built_name" != "$APP_NAME" ]]; then
  echo "error: built app is ${built_name} (${built_id}), expected ${APP_NAME} (${BUNDLE_ID})" >&2
  exit 1
fi
if [[ "$(plist_value "$SRC" NattyInstallationHandoff)" != 1 || ! -x "$SRC/Contents/MacOS/$APP_NAME" || ! -x "$SRC/Contents/Helpers/NattySessionHost" ]]; then
  echo "error: built app is incomplete or does not support session handoff; installation stopped" >&2
  exit 1
fi

# Our old build used Ghostty's name and bundle id. The official executable is lowercase "ghostty".
if [[ -d "$GHOSTTY_DST" ]]; then
  team="$(team_of "$GHOSTTY_DST")"
  exe="$(plist_value "$GHOSTTY_DST" CFBundleExecutable)"
  bid="$(plist_value "$GHOSTTY_DST" CFBundleIdentifier)"
  if [[ "$exe" == "Ghostty" && "$bid" == "$OFFICIAL_BUNDLE_ID" && "$team" != "$OFFICIAL_TEAM" ]]; then
    require_inactive_legacy "$IMPERSONATOR_PROCESS" "Natty (installed as Ghostty)"
    echo "→ removing this app's copy at $GHOSTTY_DST"
    "$LSREGISTER" -u "$GHOSTTY_DST" || true
    rm -rf "$GHOSTTY_DST"
    restore_official=1
  else
    echo "→ leaving $GHOSTTY_DST in place"
  fi
fi

if [[ ! -d "$GHOSTTY_DST" && "$restore_official" == 1 ]]; then
  newest=""
  newest_mtime=0
  for zip in "$BACKUP_DIR"/Ghostty-*-official.app.zip; do
    [[ -e "$zip" ]] || continue
    mtime="$(stat -f %m "$zip")"
    if [[ "$mtime" -gt "$newest_mtime" ]]; then
      newest="$zip"
      newest_mtime="$mtime"
    fi
  done
  if [[ -n "$newest" ]]; then
    echo "→ restoring official Ghostty from $newest"
    ditto -x -k "$newest" /Applications
    if [[ -d "$GHOSTTY_DST" ]]; then
      "$LSREGISTER" -f "$GHOSTTY_DST" || true
    else
      echo "warning: restore did not produce $GHOSTTY_DST" >&2
    fi
  fi
fi

if [[ -e "$DST" && "$(plist_value "$DST" CFBundleIdentifier)" != "$BUNDLE_ID" ]]; then
  echo "error: $DST belongs to another application" >&2
  exit 1
fi
if [[ "$(plist_value "$LEGACY_DST" CFBundleExecutable)" == "1Agent" ]]; then
  case "$(plist_value "$LEGACY_DST" CFBundleIdentifier)" in
    com.itjun.agent|com.itjun.1agent)
      legacy_installed=1
      require_inactive_legacy '^/Applications/1Agent[.]app/Contents/MacOS/1Agent( |$)' "1Agent"
      ;;
  esac
fi
# 先在目标卷准备好新包。复制失败时，旧窗口和终端都继续运行。
stage="$(mktemp -d "${DST%/*}/.natty-install.XXXXXX")"
trap 'rm -rf "$stage/$APP_BUNDLE"; rmdir "$stage" 2>/dev/null || true' EXIT
ditto "$SRC" "$stage/$APP_BUNDLE"
receipt="$(python3 "$ROOT/build.py" --prepare-installation)"

echo "→ installing to ${DST}"
if [[ -e "$DST" ]]; then
  mv "$DST" "$stage/previous"
fi
if ! mv "$stage/$APP_BUNDLE" "$DST"; then
  if [[ -d "$stage/previous" && ! -e "$DST" ]]; then
    mv "$stage/previous" "$DST" || { echo "error: previous app saved at $stage/previous" >&2; exit 1; }
    if [[ "$receipt" != null ]]; then open "$DST"; fi
  fi
  exit 1
fi
rm -rf "$stage/previous"
# Touch so Launch Services / Dock pick up the new build
touch "$DST"

installed_id="$(plist_value "$DST" CFBundleIdentifier)"
installed_name="$(plist_value "$DST" CFBundleDisplayName)"
if [[ "$installed_id" != "$BUNDLE_ID" || "$installed_name" != "$APP_NAME" ]]; then
  echo "error: installed app is ${installed_name} (${installed_id}), expected ${APP_NAME} (${BUNDLE_ID})" >&2
  exit 1
fi

# Keep Launch Services pointed at /Applications. Unregister only this build product;
# a full lsregister -dump scan is one-shot (or NATTY_LSREGISTER_SCAN=1) because it
# takes tens of seconds and DerivedData copies reappear on every xcodebuild.
"$LSREGISTER" -u "$SRC" 2>/dev/null || true
SCAN_MARKER="${HOME}/Library/Application Support/Natty/lsregister-stale-scan.done"
should_scan=0
if [[ "${NATTY_LSREGISTER_SCAN:-}" == "1" ]]; then
  should_scan=1
elif [[ ! -f "$SCAN_MARKER" ]]; then
  should_scan=1
fi
if [[ "$should_scan" == 1 ]]; then
  echo "→ scanning Launch Services for stale Natty/Ghostty build copies"
  "$LSREGISTER" -dump 2>/dev/null \
    | sed -nE 's#^path:[[:space:]]+(/.*/(Ghostty|Natty)\.app) \(0x[0-9a-f]+\)$#\1#p' \
    | sort -u \
    | while IFS= read -r stale; do
        if [[ "$stale" == "$DST" || "$stale" == "$GHOSTTY_DST" ]]; then
          continue
        fi
        echo "→ unregistering stale copy: $stale"
        "$LSREGISTER" -u "$stale" 2>/dev/null || true
      done
  mkdir -p "$(dirname "$SCAN_MARKER")"
  touch "$SCAN_MARKER"
fi
"$LSREGISTER" -f "$DST"
if [[ -d "$GHOSTTY_DST" ]]; then
  "$LSREGISTER" -f "$GHOSTTY_DST" || true
fi

echo "→ launching ${APP_NAME}"
open "$DST" || { sleep 1; open -n "$DST"; }
started=0
for _ in $(seq 1 30); do
  if pgrep -f "$OUR_PROCESS" >/dev/null 2>&1; then
    started=1
    break
  fi
  sleep 0.5
done
if [[ "$started" -ne 1 ]]; then
  echo "error: installed app did not start" >&2
  exit 1
fi
printf '%s\n' "$receipt" | python3 "$ROOT/build.py" --verify-installation
echo "→ installed app is running"
if [[ "$legacy_installed" == 1 ]]; then
  mkdir -p "$BACKUP_DIR"
  archive="$(mktemp -d "$BACKUP_DIR/1Agent-before-Natty.XXXXXX")"
  "$LSREGISTER" -u "$LEGACY_DST" || true
  mv "$LEGACY_DST" "$archive/1Agent.app.previous"
  echo "→ previous application saved to $archive"
  "$LSREGISTER" -f "$DST"
fi

# Optional Launch Services path check (osascript is ~3s). Set NATTY_VERIFY_LS_PATH=1 to enable.
if [[ "${NATTY_VERIFY_LS_PATH:-}" == "1" ]]; then
  resolved="$(osascript -e "POSIX path of (path to application id \"${BUNDLE_ID}\")" 2>/dev/null || true)"
  if [[ "$resolved" != "${DST}/" ]]; then
    echo "warning: ${BUNDLE_ID} resolves to '${resolved}', expected '${DST}/'" >&2
  fi
fi
