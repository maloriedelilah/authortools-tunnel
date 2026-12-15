# shellcheck shell=bash
# readsecret.sh — read and write the one-line secret files a deploy uses (a
# Cloudflare token, a site key's passphrase), the same way on every site.
# Vendored byte for byte, like frontdoor.sh: deploy/VENDORED.json holds its
# sha256 and CI checks it. Source it; it defines two functions and changes no
# shell option of the caller's.
#
#   read_secret FILE VAR      FILE's value, cleaned, into the variable VAR
#   write_secret FILE UID GID  a value from stdin (asked for, unechoed, on a
#                              terminal) into FILE, 0400 and owned UID:GID
#
# Both accept what an editor or a paste leaves around a value: trailing
# newlines or CRLFs, and spaces or tabs at either end. Both refuse what a
# value can't be: nothing at all, a NAME= prefix (a whole .env line pasted
# in), quotes around it, or whitespace inside it. A refusal says Did /
# Expected / Got / Next on stderr and returns 1; it never prints the value,
# and gives its length at most. Neither prints the value under a caller's
# `set -x` either: tracing is off inside them and restored on the way out.
# write_secret refuses before it touches the old file, writes FILE.new
# owner-only from the start, sets its owner, then renames it over FILE in
# the same folder, so FILE is always the old value or the new one, whole.

_rs_fail() {  # did expected got next
  printf '!!! secret: %s failed.\n    Did:      %s\n    Expected: %s\n    Got:      %s\n    Next:     %s\n' \
    "${_rs_step:-reading a secret}" "$1" "$2" "$3" "$4" >&2
}

# _rs_clean VALUE: the cleaned value into _rs_out, or a refusal (return 1)
# naming what's wrong in _rs_why. Never prints anything.
_rs_clean() {
  local v="$1"
  # Whitespace at either end: newlines, CRs, spaces and tabs.
  v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"
  _rs_out="" _rs_why=""
  if [ -z "$v" ]; then _rs_why="nothing but whitespace (or nothing at all)"; return 1; fi
  # NAME=VALUE, but not base64's = padding: after the first =, something
  # other than more =.
  if [[ "$v" =~ ^[A-Za-z_][A-Za-z0-9_]*=(.*)$ && "${BASH_REMATCH[1]}" =~ [^=] ]]; then _rs_why="a NAME= line (${#v} characters), not a bare value: a whole .env line was pasted in"; return 1; fi
  if [[ "$v" == \"*\" || "$v" == \'*\' ]]; then _rs_why="a value in quotes (${#v} characters, quotes included); the quotes would be sent as part of it"; return 1; fi
  if [[ "$v" =~ [[:space:]] ]]; then _rs_why="whitespace inside the value (${#v} characters), so it's more than one value or a broken paste"; return 1; fi
  _rs_out="$v"
}

read_secret() {
  # Every local is _rs_-prefixed, and VAR may not be: printf -v would set
  # the local, not the caller's variable, and report success.
  local _rs_x="" _rs_step="reading ${1:-a secret}" _rs_raw
  case "$-" in *x*) _rs_x=1 ;; esac
  { set +x; } 2>/dev/null
  if [ "$#" != 2 ] || ! [[ "$2" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
    _rs_fail "read_secret $*" "read_secret FILE VAR" "$# argument(s), or a VAR that isn't a variable name" "call it as read_secret FILE VAR"
    [ -z "$_rs_x" ] || set -x; return 1
  fi
  if [[ "$2" == _rs_* ]]; then
    _rs_fail "read_secret $1 $2" "a VAR outside readsecret.sh's own names" "$2, which starts with _rs_, readsecret.sh's own prefix, so the value would never reach you" "pick another variable name"
    [ -z "$_rs_x" ] || set -x; return 1
  fi
  if [ ! -f "$1" ]; then
    _rs_fail "read $1" "a file holding the secret" "no such file" "write it with write_secret (or the card's deploy steps), then run this again"
    [ -z "$_rs_x" ] || set -x; return 1
  fi
  if ! _rs_raw="$(cat -- "$1" 2>/dev/null; printf x)"; then
    _rs_fail "read $1" "a file this user can read" "$(id -un) (uid $(id -u)) can't read it" "run this as the user the deploy runs as (root on the boxes), or fix the file's owner"
    [ -z "$_rs_x" ] || set -x; return 1
  fi
  _rs_raw="${_rs_raw%x}"
  if ! _rs_clean "$_rs_raw"; then
    _rs_raw=""
    _rs_fail "read $1" "one value: no NAME=, no quotes, no spaces inside" "$_rs_why" "rewrite it with write_secret, pasting only the value"
    _rs_out=""; [ -z "$_rs_x" ] || set -x; return 1
  fi
  _rs_raw=""
  printf -v "$2" '%s' "$_rs_out"
  _rs_out=""
  [ -z "$_rs_x" ] || set -x
  return 0
}

write_secret() {
  local _rs_x="" _rs_step="writing ${1:-a secret}" file="${1:-}" uid="${2:-}" gid="${3:-}" raw="" dir new
  case "$-" in *x*) _rs_x=1 ;; esac
  { set +x; } 2>/dev/null
  if [ "$#" != 3 ] || ! [[ "$uid" =~ ^[0-9]+$ && "$gid" =~ ^[0-9]+$ ]]; then
    _rs_fail "write_secret $*" "write_secret FILE UID GID" "$# argument(s), or a UID or GID that isn't a number" "call it as write_secret FILE UID GID, e.g. write_secret secrets/cloudflare_api_token 10001 10001"
    [ -z "$_rs_x" ] || set -x; return 1
  fi
  dir="$(dirname -- "$file")"; new="${file}.new"
  if [ ! -d "$dir" ]; then
    _rs_fail "write $file" "its folder, $dir, to exist" "no such folder" "make it first (install -d -m 0755 $dir), then run this again"
    [ -z "$_rs_x" ] || set -x; return 1
  fi
  if [ -t 0 ]; then
    printf 'Paste the value for %s, then press Enter (nothing will show): ' "$file" >&2
    IFS= read -rs raw || true; printf '\n' >&2
  else
    raw="$(cat; printf x)"; raw="${raw%x}"
  fi
  if ! _rs_clean "$raw"; then
    raw=""
    _rs_fail "write $file" "one value: no NAME=, no quotes, no spaces inside" "$_rs_why" "run it again and paste only the value. $file was not touched"
    _rs_out=""; [ -z "$_rs_x" ] || set -x; return 1
  fi
  raw=""
  rm -f -- "$new"
  # set -C: if something recreates FILE.new (or a link) after the rm, the
  # write fails rather than follow it.
  if ! ( umask 077; set -C; printf '%s' "$_rs_out" >"$new" ) 2>/dev/null \
     || ! chown "$uid:$gid" -- "$new" 2>/dev/null || ! chmod 0400 -- "$new" 2>/dev/null; then
    _rs_out=""; rm -f -- "$new"
    _rs_fail "write $new, owner $uid:$gid, mode 0400" "a written file with that owner" "the write, chown or chmod failed (setting another owner needs root)" "run it again as root (sudo). $file was not touched"
    [ -z "$_rs_x" ] || set -x; return 1
  fi
  _rs_out=""
  if ! mv -f -- "$new" "$file" 2>/dev/null; then
    rm -f -- "$new"
    _rs_fail "rename $new over $file" "the new file in place" "the rename failed" "check the folder's permissions. $file was not touched"
    [ -z "$_rs_x" ] || set -x; return 1
  fi
  printf 'wrote %s: %s:%s, 0400, %s characters\n' "$file" "$uid" "$gid" "$(wc -c <"$file" | tr -d ' ')" >&2
  [ -z "$_rs_x" ] || set -x
  return 0
}
