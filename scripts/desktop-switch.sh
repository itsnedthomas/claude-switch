#!/bin/zsh
# Switch the Claude Desktop app between Claude accounts in a few seconds, without logging out.
# Swaps only the app's sign-in (cookies, web storage, its saved login tokens). Sessions, Cowork,
# settings, extensions and MCP setup stay shared: they live outside the swapped set.
#
#   desktop-switch.sh status          which account the app is on, which are saved
#   desktop-switch.sh                 switch to the other account
#   desktop-switch.sh <account-uuid>  switch to that account
#   DRY=1 desktop-switch.sh           print what would happen, change nothing
#   desktop-switch.sh rehome [uuid]   only move the shared session list under that account (app must be quit)
#
# Run it from Terminal or Claude Switch, not from a chat inside the Desktop app: it quits the app.
set -euo pipefail
setopt null_glob

B="${CLAUDE_APP_DIR:-$HOME/Library/Application Support/Claude}"   # override only in tests
P="${CLAUDE_PROFILES_DIR:-$HOME/Library/Application Support/Claude-profiles}"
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

# When accounts share one session list, their folders in claude-code-sessions/<account>/<org> are
# symlinks to a single real folder. The app will not save into a symlink ("Failed to save session:
# ENOTDIR" in main.log): sessions then vanish from the sidebar at the next restart. So the real
# folder must sit under the account the app is signed in to, and the others link to it.
# Does nothing when the account's folders are not linked to anything.
rehome_sessions() {
  local acct=$1 S="$B/claude-code-sessions" a o p real= org=
  [[ -d $S && -n $acct ]] || return 0
  local -a links
  # Every <account>/<org> path, seen through a linked account folder or not.
  for a in "$S"/*(N); do
    [[ -d $a ]] || continue
    for o in "$a"/*(N); do
      [[ -d $o ]] || continue
      if [[ -L $a || -L $o ]]; then links+=("${a:t}/${o:t}"); fi
    done
  done
  # The linked group this account belongs to: paths that resolve to the same real folder.
  for p in $links; do [[ ${p%%/*} == $acct ]] && { real=${${:-$S/$p}:A}; break; }; done
  if [[ -z $real ]]; then
    for p in $links; do [[ ${${:-$S/$p}:A:h:t} == $acct ]] && { real=${${:-$S/$p}:A}; break; }; done
  fi
  [[ -n $real && -d $real ]] || return 0
  local -a group; for p in $links; do [[ ${${:-$S/$p}:A} == $real ]] && group+=($p); done
  # The org folder the app uses for this account: the one its scratch workspaces sit under.
  local -a sw; sw=("$B/scratch-workspaces/$acct"/*(N/om))
  (( ${#sw} )) && org=${sw[1]:t}
  if [[ -z $org ]]; then for p in $group; do [[ ${p%%/*} == $acct ]] && { org=${p#*/}; break; }; done; fi
  [[ -n $org ]] || org=${real:t}
  local dest="$S/$acct/$org"
  if [[ $real == ${dest:A} && ! -L "$S/$acct" && ! -L $dest ]]; then return 0; fi
  echo "Moving the shared session list under ${acct:0:8} so the app can save to it."
  [[ $DRY == 1 ]] && { echo "+ move $real -> $dest, relink ${#group} path(s)"; return 0; }
  # Take the links away (links only, never a real folder), move the store, put the links back.
  for a in "$S"/*(N@); do [[ ${a:A} == ${real:h} || ${a:t} == $acct ]] && rm "$a" && mkdir "$a"; done
  for p in $group; do [[ -L "$S/$p" ]] && rm "$S/$p"; done
  mkdir -p "$S/$acct"
  [[ -e $dest ]] && { echo "Session folder $dest is in the way; left the session list where it was."; return 1; }
  mv "$real" "$dest"
  group+=("${real:h:t}/${real:t}")
  for p in ${(u)group}; do
    [[ $p == "$acct/$org" || -e "$S/$p" ]] && continue
    mkdir -p "$S/${p%%/*}"
    if [[ ${p%%/*} == $acct ]]; then ln -s "$org" "$S/$p"; else ln -s "../$acct/$org" "$S/$p"; fi
  done
}

[[ ${1:-} == status ]] && { status; exit 0; }
if [[ ${1:-} == rehome ]]; then
  running && [[ -z ${CLAUDE_APP_DIR:-} ]] && { echo "Quit Claude first."; exit 1; }
  rehome_sessions "${2:-$(current)}"; exit $?
fi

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

# 4. Move the shared session list under the account the app is about to open as.
rehome_sessions "$TARGET" || true

# 5. Keep the last 5 backups only.
if [[ $DRY != 1 ]]; then
  bk=("$P"/.backups/*(/On)); (( ${#bk} > 5 )) && rm -rf "${bk[@]:5}"
fi

# 6. Reopen the app.
run open -b "$APP_ID"
echo "$NOTE"
