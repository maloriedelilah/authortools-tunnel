#!/usr/bin/env bash
# shellcheck disable=SC2015  # pass || fail on purpose: pass never fails
# Tests readsecret.sh: what read_secret accepts and refuses, that neither
# function prints the value (even under the caller's set -x), and that
# write_secret leaves the old file alone on a refusal and writes 0400.
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
# shellcheck source=/dev/null
. "$here/readsecret.sh"
fails=0
pass() { echo "  ok   $1"; }
fail() { echo "  FAIL $1"; fails=$((fails + 1)); }
SECRET='cfat_AbC123-xyz_9876543210'
f="$work/token"

reads() {  # label, file content (printf format), expected value
  # shellcheck disable=SC2059  # the content is a format, on purpose
  printf "$2" "$SECRET" >"$f"; local got="" err
  if err="$(read_secret "$f" got 2>&1)"; then
    read_secret "$f" got 2>/dev/null
    if [ "$got" = "$3" ]; then pass "$1"; else fail "$1 (got a different value)"; fi
  else fail "$1 (refused: $err)"; fi
}
refuses() {  # label, file content, a phrase the refusal should say
  # shellcheck disable=SC2059
  printf "$2" "$SECRET" >"$f"; local got="unset" err
  if err="$(read_secret "$f" got 2>&1)"; then fail "$1 (accepted)"; return; fi
  if grep -q -- "$3" <<<"$err"; then pass "$1"; else fail "$1 (said: $err)"; fi
  if grep -q -- "$SECRET" <<<"$err"; then fail "  ...and printed the value"; fi
  for l in "Did:" "Expected:" "Got:" "Next:"; do grep -q -- "    $l" <<<"$err" || fail "  ...missing $l"; done
}

echo "read_secret accepts"
reads "a bare value" "%s" "$SECRET"
reads "a trailing newline" "%s\n" "$SECRET"
reads "CRLF" "%s\r\n" "$SECRET"
reads "several trailing newlines" "%s\n\n\n" "$SECRET"
reads "spaces and tabs at either end" " \t%s \t\n" "$SECRET"
reads "base64 with = padding" "QUJDREVGRw==" "QUJDREVGRw=="
reads "a value ending in ==, newline" "abc123==\n" "abc123=="

echo "read_secret refuses"
refuses "an empty file" "" "nothing but whitespace"
refuses "whitespace only" " \n\t\n" "nothing but whitespace"
refuses "a NAME= line" "CF_API_TOKEN=%s\n" "a NAME= line"
refuses "a NAME= line whose value is base64" "KEY=%s==\n" "a NAME= line"
refuses "an export NAME= line" "export CF_API_TOKEN=%s\n" "whitespace inside"
refuses "double quotes" "\"%s\"\n" "a value in quotes"
refuses "single quotes" "'%s'" "a value in quotes"
refuses "a space inside" "abc %s" "whitespace inside"
refuses "two lines" "%s\ndef\n" "whitespace inside"
rm -f "$f"; err="$(read_secret "$f" got 2>&1)" && fail "a missing file (accepted)" || { grep -q "no such file" <<<"$err" && pass "a missing file" || fail "a missing file ($err)"; }
err="$(read_secret "$f" 2>&1)" && fail "one argument (accepted)" || pass "one argument"
err="$(read_secret "$f" 'bad-name' 2>&1)" && fail "a bad variable name (accepted)" || pass "a bad variable name"

# Each refuse() above put the value inside the content; check those lines too.
printf "CF_API_TOKEN=%s\n" "$SECRET" >"$f"; err="$(read_secret "$f" got 2>&1)"
grep -q -- "$SECRET" <<<"$err" && fail "a NAME= refusal never prints the value" || pass "a NAME= refusal never prints the value"

echo "read_secret refuses its own names for VAR (Errata, AA-188)"
printf '%s\n' "$SECRET" >"$f"
for v in _rs_out _rs_raw _rs_x; do
  unset got; err="$(read_secret "$f" "$v" 2>&1)" && fail "VAR=$v (accepted)" || { grep -q "starts with _rs_" <<<"$err" && pass "VAR=$v: refused, by name" || fail "VAR=$v ($err)"; }
done
raw=""; read_secret "$f" raw 2>/dev/null && [ "$raw" = "$SECRET" ] && pass "VAR=raw reaches the caller" || fail "VAR=raw reaches the caller"
file=""; read_secret "$f" file 2>/dev/null && [ "$file" = "$SECRET" ] && pass "VAR=file reaches the caller" || fail "VAR=file reaches the caller"
v=""; read_secret "$f" v 2>/dev/null && [ "$v" = "$SECRET" ] && pass "VAR=v reaches the caller" || fail "VAR=v reaches the caller"

echo "nothing under the caller's set -x"
printf '%s\n' "$SECRET" >"$f"
trace="$(bash -c '. "$1"; set -x; read_secret "$2" v; echo "len=${#v}"' _ "$here/readsecret.sh" "$f" 2>&1)"
grep -q -- "$SECRET" <<<"$trace" && fail "read_secret's trace shows no value" || pass "read_secret's trace shows no value"
grep -q "len=${#SECRET}" <<<"$trace" && pass "  ...and the value arrives" || fail "  ...and the value arrives ($trace)"
grep -q '^+ echo' <<<"$trace" && pass "  ...and tracing is back on afterwards" || fail "  ...and tracing is back on afterwards"
trace="$(printf '%s\n' "$SECRET" | bash -c '. "$1"; set -x; write_secret "$2" "$(id -u)" "$(id -g)"' _ "$here/readsecret.sh" "$work/w" 2>&1)"
grep -q -- "$SECRET" <<<"$trace" && fail "write_secret's trace shows no value" || pass "write_secret's trace shows no value"
untraced="$(bash -c '. "$1"; read_secret "$2" v' _ "$here/readsecret.sh" "$f" 2>&1)"
[ -z "$untraced" ] && pass "read_secret prints nothing on success" || fail "read_secret prints nothing on success ($untraced)"

echo "write_secret"
w="$work/secrets/cloudflare_api_token"; mkdir -p "$work/secrets"
printf '%s\r\n' "$SECRET" | write_secret "$w" "$(id -u)" "$(id -g)" 2>/dev/null && pass "writes a pasted value with CRLF" || fail "writes a pasted value with CRLF"
[ "$(cat "$w")" = "$SECRET" ] && pass "  ...as the bare value, no newline" || fail "  ...as the bare value, no newline"
[ "$(stat -c %a "$w")" = 400 ] && pass "  ...at 0400" || fail "  ...at 0400 ($(stat -c %a "$w"))"
[ "$(stat -c %u:%g "$w")" = "$(id -u):$(id -g)" ] && pass "  ...owned as asked" || fail "  ...owned as asked"
[ ! -e "$w.new" ] && pass "  ...with no .new left" || fail "  ...with no .new left"
for bad in "" "   " "CF_API_TOKEN=$SECRET" "\"$SECRET\""; do
  out="$(printf '%s\n' "$bad" | write_secret "$w" "$(id -u)" "$(id -g)" 2>&1)" && fail "refuses '${bad:0:14}…' (accepted)" || pass "refuses '${bad:0:14}…'"
  [ "$(cat "$w")" = "$SECRET" ] && pass "  ...and the old file is untouched" || fail "  ...and the old file is untouched"
  grep -q -- "$SECRET" <<<"$out" && fail "  ...and never prints the value"
  [ ! -e "$w.new" ] || fail "  ...and leaves no .new"
done
out="$(printf 'x\n' | write_secret "$work/nope/f" "$(id -u)" "$(id -g)" 2>&1)" && fail "a missing folder (accepted)" || { grep -q "no such folder" <<<"$out" && pass "a missing folder" || fail "a missing folder ($out)"; }
out="$(printf 'x\n' | write_secret "$w" abc 0 2>&1)" && fail "a UID that isn't a number (accepted)" || pass "a UID that isn't a number"
if [ "$(id -u)" != 0 ]; then
  out="$(printf 'newvalue\n' | write_secret "$w" 0 0 2>&1)" && fail "another owner without root (accepted)" || pass "another owner without root: refused"
  [ "$(cat "$w")" = "$SECRET" ] && pass "  ...and the old file is untouched" || fail "  ...and the old file is untouched"
  [ ! -e "$w.new" ] && pass "  ...and no .new is left" || fail "  ...and no .new is left"
fi

echo
if [ "$fails" = 0 ]; then echo "readsecret: all passed"; else echo "readsecret: $fails failed"; exit 1; fi
