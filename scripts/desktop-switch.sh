#!/bin/zsh
# Switch the Claude Desktop app between Claude accounts in a few seconds, without logging out.
# Swaps only the app's sign-in (cookies, web storage, its saved login tokens). Sessions, Cowork,
# settings, extensions and MCP setup stay shared: they live outside the swapped set.
#
#   desktop-switch.sh status          which account the app is on, which are saved
#   desktop-switch.sh                 switch to the other account
#   desktop-switch.sh <account-uuid>  switch to that account
#   DRY=1 desktop-switch.sh           print what would happen, change nothing
#
# Run it from Terminal or Claude Switch, not from a chat inside the Desktop app: it quits the app.
set -euo pipefail
setopt null_glob

B="$HOME/Library/Application Support/Claude"
P="$HOME/Library/Application Support/Claude-profiles"
APP_ID=com.anthropic.claudefordesktop
BIN=/Applications/Claude.app/Contents/MacOS/Claude
ITEMS=(Cookies Cookies-journal "Local Storage" "Session Storage" IndexedDB WebStorage)
KEYS='["oauth:tokenCache","oauth:tokenCacheV2","lastKnownAccountUuid"]'
DRY=${DRY:-0}
TS=$(date +%Y%m%d-%H%M%S)
HERE=${0:A:h}
[[ -f $HERE/accounts.conf ]] && source "$HERE/accounts.conf"
KNOWN=(${PRIMARY_ACCOUNT:-} ${LINKED_ACCOUNTS[@]:-})

run() { echo "+ ${(q-)@}"; [[ $DRY == 1 ]] || "$@"; }
running() { [[ $(ps -axo comm= | grep -cx "$BIN") -gt 0 ]]; }
current() { jq -r '.lastKnownAccountUuid // empty' "$B/config.json" 2>/dev/null; }
saved() { local d; for d in "$P"/*(/); do [[ ${d:t} == .* ]] || print -r -- ${d:t}; done; }

status() {
  echo "Desktop app is on: $(current || echo unknown)$(running && echo ' (running)' || echo ' (quit)')"
  echo "Saved sign-ins:    $(saved | tr '\n' ' ')"
}

[[ ${1:-} == status ]] && { status; exit 0; }

CUR=$(current)
TARGET=${1:-}
if [[ -z $TARGET ]]; then
  for a in $KNOWN; do [[ $a != "$CUR" ]] && { TARGET=$a; break; }; done
fi
[[ -n $TARGET ]] || { echo "No other account known. Pass its account UUID."; exit 1; }
[[ $TARGET == "$CUR" ]] && { echo "The Desktop app is already on $TARGET."; exit 0; }
[[ -n $CUR ]] || { echo "Can't tell which account the app is on (no lastKnownAccountUuid); stopping."; exit 1; }

echo "Switching the Claude Desktop app: ${CUR:0:8} -> ${TARGET:0:8}"

# 1. Quit the app politely and wait; never force-quit (it may be writing session files).
if running; then
  run osascript -e "tell application id \"$APP_ID\" to quit"
  if [[ $DRY != 1 ]]; then
    for i in {1..60}; do running || break; sleep 0.5; done
    running && { echo "Claude is still running after 30 s (a dialog may be open). Nothing was changed."; exit 1; }
  fi
fi

# 2. Back up the current sign-in, then save it as this account's profile.
run mkdir -p "$P/.backups/$TS" "$P/$CUR.new"
for it in $ITEMS; do
  [[ -e "$B/$it" ]] || continue
  run ditto "$B/$it" "$P/.backups/$TS/$it"
  run ditto "$B/$it" "$P/$CUR.new/$it"
done
if [[ $DRY == 1 ]]; then echo "+ save $KEYS from config.json -> $P/$CUR/auth.json"
else
  jq --argjson k "$KEYS" 'with_entries(select(.key as $x | $k | index($x)))' "$B/config.json" > "$P/$CUR.new/auth.json"
  cp -p "$B/config.json" "$P/.backups/$TS/config.json"
  rm -rf "$P/$CUR"; mv "$P/$CUR.new" "$P/$CUR"; chmod -R go-rwx "$P"
fi

# 3. Put the target's sign-in in place (or none, so the app asks to sign in the first time).
for it in $ITEMS; do run rm -rf "$B/$it"; done
if [[ -d "$P/$TARGET" ]]; then
  for it in $ITEMS; do [[ -e "$P/$TARGET/$it" ]] && run ditto "$P/$TARGET/$it" "$B/$it"; done
  if [[ $DRY == 1 ]]; then echo "+ merge $P/$TARGET/auth.json into config.json"
  else
    jq --argjson k "$KEYS" --slurpfile a "$P/$TARGET/auth.json" \
      'with_entries(select(.key as $x | $k | index($x) | not)) + $a[0]' "$B/config.json" > "$B/config.json.switch-$TS"
    chmod 600 "$B/config.json.switch-$TS"; mv "$B/config.json.switch-$TS" "$B/config.json"
  fi
  NOTE="Signed in as ${TARGET:0:8}."
else
  if [[ $DRY == 1 ]]; then echo "+ remove $KEYS from config.json (first switch: the app will ask you to sign in)"
  else
    jq --argjson k "$KEYS" 'with_entries(select(.key as $x | $k | index($x) | not))' "$B/config.json" > "$B/config.json.switch-$TS"
    chmod 600 "$B/config.json.switch-$TS"; mv "$B/config.json.switch-$TS" "$B/config.json"
  fi
  NOTE="First switch to this account: sign in to it once in the app. Every switch after that is instant."
fi

# 4. Keep the last 5 backups only.
if [[ $DRY != 1 ]]; then
  bk=("$P"/.backups/*(/On)); (( ${#bk} > 5 )) && rm -rf "${bk[@]:5}"
fi

# 5. Reopen the app.
run open -b "$APP_ID"
echo "$NOTE"
