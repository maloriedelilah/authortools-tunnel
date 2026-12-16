#!/usr/bin/env bash
# Runs the shared image's entrypoint.sh against a mock Cloudflare API
# (mock_cf.py) and checks what it leaves in DNS and what it hands
# cloudflared. Carried over from account's tunnel/test (AC-7 onwards, KS-31),
# with Write's A/B pair (WR-137) added. A cutover leans on this: switching DOMAIN to account.authortools.net
# must turn the live A record into the tunnel's CNAME in place, and clear any
# record a CNAME can't sit beside (an AAAA, a second A), without touching
# other names. The guards (AC-7) must refuse a DOMAIN outside TUNNEL_ALLOWED,
# a missing TUNNEL_NAME (AC-12) and a CNAME that belongs to someone else,
# before changing anything.
#
#   test/provision.sh        (needs bash, python3, curl, jq)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
entry="$here/../entrypoint.sh"
work="$(mktemp -d)"
trap 'kill "${mock_pid:-}" 2>/dev/null; rm -rf "$work"' EXIT

# cloudflared is exec'd last; this one records its arguments and environment.
mkdir -p "$work/bin"
cat >"$work/bin/cloudflared" <<'SH'
#!/bin/sh
echo "$@" >"$CLOUDFLARED_OUT.args"
env >"$CLOUDFLARED_OUT.env"
SH
chmod +x "$work/bin/cloudflared"

ALLOWED="account.authortools.net,account-tunnel.authortools.net"
# Cloudflare's ids are 32 hex digits (PLAT-154 refuses anything else).
ACCT="0123456789abcdef0123456789abcdef"
ZONE_ID="fedcba9876543210fedcba9876543210"
fails=0
pass() { echo "  ok   $1"; }
fail() { echo "  FAIL $1"; fails=$((fails + 1)); }
check() { # check NAME JQ_EXPR  (against the mock's final state)
  if echo "$state" | jq -e "$2" >/dev/null; then pass "$1"; else fail "$1"; echo "$state" | jq -c '.records' | sed 's/^/       /'; fi
}

# labels: the run's log says Did / Expected / Got / Next / So far (AC-59).
labels() {
  local missing=""
  for l in "Did:" "Expected:" "Got:" "Next:" "So far:"; do grep -q "^    $l" "$work/log" || missing="$missing $l"; done
  if [ -z "$missing" ]; then pass "says Did / Expected / Got / Next / So far"; else fail "says Did / Expected / Got / Next / So far (missing:$missing)"; sed 's/^/       /' "$work/log"; fi
}
logs() { # logs NAME PATTERN: the run's log matches PATTERN (grep -E)
  if grep -qE -- "$2" "$work/log"; then pass "$1"; else fail "$1"; sed 's/^/       /' "$work/log"; fi
}

# run NAME DOMAIN RECORDS_JSON [TUNNELS_JSON] [EXPECT: start|refuse|retry|dry0|dry3|dry4]
# dry0/dry3/dry4 run with DRY_RUN=1 and expect that exit code, no cloudflared.
# retry: a call keeps failing (MOCK_FAIL), so it is still retrying at the timeout.
# Extra environment for the entrypoint goes in $EXTRA (e.g. "TUNNEL_TAKEOVER=1").
run() {
  echo "$1"
  local expect="${5:-start}" port="" limit=20
  case "$expect" in refuse|retry) limit=4 ;; esac
  local dry=""
  case "$expect" in dry*) dry="DRY_RUN=1" ;; esac
  rm -f "$work/cf.args" "$work/cf.env" "$work/port"
  # Port 0: the kernel picks a free port and the mock writes down the one
  # it got. A guessed port could already be taken on the runner (WR-33).
  MOCK_RECORDS="$3" MOCK_TUNNELS="${4:-[]}" MOCK_FAIL="${MOCK_FAIL:-}" MOCK_TOKEN="${MOCK_TOKEN:-}" MOCK_ZONE="${MOCK_ZONE:-}" MOCK_ZONE_NAME="${MOCK_ZONE_NAME:-authortools.net}" python3 "$here/mock_cf.py" 0 "$work/port" &
  mock_pid=$!
  for _ in $(seq 1 50); do [ -s "$work/port" ] && break; sleep 0.1; done
  port="$(cat "$work/port" 2>/dev/null)"
  if [ -z "$port" ] || ! curl -sf "http://127.0.0.1:$port/__state" >/dev/null; then
    fail "the mock Cloudflare API came up"
    kill "$mock_pid" 2>/dev/null; wait "$mock_pid" 2>/dev/null
    state='{"records": [], "calls": [{"method": "MOCK-DOWN"}]}'
    return
  fi
  rm -rf "$work/run"; mkdir -p "$work/run"
  # TOKEN_ENV: how the API token arrives (default: the environment, as on a laptop). The run token is written
  # under $work/run, standing in for the container's tmpfs.
  env CF_API="http://127.0.0.1:$port" ${TOKEN_ENV-CLOUDFLARE_API_TOKEN=test-token} CF_ACCOUNT_ID="${ACCT_OVERRIDE-$ACCT}" CF_ZONE_ID="${ZONE_OVERRIDE-$ZONE_ID}" \
    TUNNEL_TOKEN_PATH="$work/run/tunnel/token" TUNNEL_TOKEN=stale-env-token \
    DOMAIN="$2" TUNNEL_ALLOWED="${ALLOWED_OVERRIDE-$ALLOWED}" TUNNEL_NAME="${NAME_OVERRIDE-authortools-account}" ${EXTRA:-} \
    CLOUDFLARED_OUT="$work/cf" PATH="$work/bin:$PATH" $dry \
    timeout "$limit" sh "$entry" >"$work/log" 2>&1
  rc=$?
  state="$(curl -s "http://127.0.0.1:$port/__state")"
  kill "$mock_pid"; wait "$mock_pid" 2>/dev/null
  if [ -n "$dry" ]; then
    want="${expect#dry}"
    if [ "$rc" = "$want" ] && [ ! -f "$work/cf.args" ]; then
      pass "dry run exits $want and never starts cloudflared"
    else
      fail "dry run exits $want (rc=$rc)"; sed 's/^/       /' "$work/log"
    fi
  elif [ "$expect" = retry ]; then
    if [ "$rc" = 124 ] && [ ! -f "$work/cf.args" ] && grep -q "retrying in" "$work/log"; then
      pass "keeps retrying and never starts cloudflared"
    else
      fail "keeps retrying (rc=$rc)"; sed 's/^/       /' "$work/log"
    fi
  elif [ "$expect" = start ]; then
    if [ "$rc" = 0 ] && [ -f "$work/cf.args" ]; then
      pass "provisions, then starts cloudflared"
    else
      fail "provisions, then starts cloudflared (rc=$rc)"; sed 's/^/       /' "$work/log"
    fi
  else
    if [ "$rc" = 124 ] && [ ! -f "$work/cf.args" ] && grep -q "REFUSED" "$work/log"; then
      pass "refuses, says why, and never starts cloudflared"
    else
      fail "refuses (rc=$rc)"; sed 's/^/       /' "$work/log"
    fi
  fi
}

D=account.authortools.net
A='{"id":"a1","type":"A","name":"account.authortools.net","content":"192.0.2.10","proxied":true}'
A2='{"id":"a2","type":"A","name":"account.authortools.net","content":"192.0.2.11","proxied":true}'
AAAA='{"id":"v6","type":"AAAA","name":"account.authortools.net","content":"2001:db8::10","proxied":true}'
OTHER='{"id":"o1","type":"A","name":"ad-copy.authortools.net","content":"192.0.2.20","proxied":true}'
OURS='{"id":"c1","type":"CNAME","name":"account.authortools.net","content":"tun-keep.cfargotunnel.com","proxied":true}'
THEIRS='{"id":"c2","type":"CNAME","name":"account.authortools.net","content":"tun-copy.cfargotunnel.com","proxied":true}'
KEEP='[{"id":"tun-keep","name":"authortools-account"}]'
one_cname='[.records[] | select(.name == "account.authortools.net")] | length == 1 and .[0].type == "CNAME" and .[0].proxied == true and (.[0].content | endswith(".cfargotunnel.com"))'
no_writes='[.calls[] | select(.method != "GET")] | length == 0'

run "A + AAAA (the live record today): A becomes the CNAME, AAAA goes" "$D" "[$A,$AAAA,$OTHER]"
check "exactly one record on the name, the tunnel CNAME, proxied" "$one_cname"
check "the A record was overwritten in place (same id)" '[.records[] | select(.name == "account.authortools.net")][0].id == "a1"'
check "the AAAA was deleted before the overwrite" '[.calls[] | select(.method == "DELETE" or (.method == "PUT" and (.path | contains("dns_records"))))] | map(.method) == ["DELETE", "PUT"]'
check "other names untouched" '[.records[] | select(.name == "ad-copy.authortools.net")] | length == 1 and .[0].type == "A"'
check "ingress points the host at caddy:8080" '[.calls[] | select(.path | endswith("/configurations"))][0].data.config.ingress[0] == {"hostname": "account.authortools.net", "service": "http://caddy:8080"}'
check "the tunnel is created as authortools-account" '[.calls[] | select(.method == "POST" and (.path | endswith("/cfd_tunnel")))][0].data.name == "authortools-account"'
if grep -q -- "--grace-period 30s" "$work/cf.args"; then pass "cloudflared drains for 30 s on SIGTERM (--grace-period), so a pair can roll"; else fail "cloudflared gets --grace-period 30s: $(cat "$work/cf.args")"; fi
if grep -q -- "run --token-file $work/run/tunnel/token\$" "$work/cf.args"; then pass "cloudflared gets the run token as --token-file (KS-31)"; else fail "cloudflared gets the run token as --token-file (KS-31): $(cat "$work/cf.args")"; fi
if [ "$(cat "$work/run/tunnel/token" 2>/dev/null)" = run-token ]; then pass "the token file holds the run token"; else fail "the token file holds the run token"; fi
if [ "$(stat -c %a "$work/run/tunnel/token" 2>/dev/null)" = 400 ]; then pass "the token file is 0400"; else fail "the token file is 0400 ($(stat -c %a "$work/run/tunnel/token" 2>/dev/null))"; fi
if ! grep -q -E '^TUNNEL_TOKEN(_FILE)?=' "$work/cf.env"; then pass "no TUNNEL_TOKEN in cloudflared's environment (it would win over the file)"; else fail "no TUNNEL_TOKEN in cloudflared's environment"; grep TUNNEL_TOKEN "$work/cf.env" | sed 's/^/       /'; fi
if ! grep -q 'run-token' "$work/cf.args"; then pass "the run token is not on cloudflared's command line"; else fail "the run token is not on cloudflared's command line: $(cat "$work/cf.args")"; fi
if ! grep -q -E '^(CLOUDFLARE_API_TOKEN|CLOUDFLARE_API_TOKEN_FILE|CF_ACCOUNT_ID|CF_ZONE_ID)=' "$work/cf.env" && ! grep -q 'test-token' "$work/cf.env"; then
  pass "cloudflared's environment has no API token or account/zone ids"
else
  fail "cloudflared's environment has no API token or account/zone ids"; grep -E 'CLOUDFLARE|CF_|test-token' "$work/cf.env" | sed 's/^/       /'
fi
if ! grep -q 'test-token' "$entry" && grep -q -- '-K -' "$entry"; then pass "curl reads the API token from stdin, not argv"; else fail "curl reads the API token from stdin, not argv"; fi

run "two A records: one kept and overwritten, the other deleted" "$D" "[$A,$A2]"
check "exactly one record on the name, the tunnel CNAME" "$one_cname"

run "a rerun (our CNAME, existing tunnel): updated in place, nothing deleted" "$D" "[$OURS]" "$KEEP"
check "exactly one record, the CNAME, same id" "($one_cname)"' and ([.records[] | select(.name == "account.authortools.net")][0].id == "c1")'
check "points at the existing tunnel" '[.records[] | select(.name == "account.authortools.net")][0].content == "tun-keep.cfargotunnel.com"'
check "no new tunnel, no deletes" '[.calls[] | select(.method == "DELETE" or (.method == "POST" and (.path | endswith("/cfd_tunnel"))))] | length == 0'

run "no record yet (the test hostname): created" "account-tunnel.authortools.net" "[$A]"
check "a CNAME for the test hostname" '[.records[] | select(.name == "account-tunnel.authortools.net")] | length == 1 and .[0].type == "CNAME"'
check "the live A record untouched" '[.records[] | select(.name == "account.authortools.net")] == [{"id":"a1","type":"A","name":"account.authortools.net","content":"192.0.2.10","proxied":true}]'

run "a typo'd DOMAIN (another site's name) is refused" "ad-copy.authortools.net" "[$OTHER]" "" refuse
labels
logs "So far: nothing written" '^    So far:   nothing written at Cloudflare$'
check "no Cloudflare call at all" '.calls | length == 0'
check "the other site's record untouched" '[.records[] | select(.name == "ad-copy.authortools.net")] | length == 1 and .[0].type == "A"'

NAME_OVERRIDE="" run "no TUNNEL_NAME at all is refused" "$D" "[$A]" "" refuse
labels
check "no Cloudflare call at all" '.calls | length == 0'

ALLOWED_OVERRIDE="" run "no TUNNEL_ALLOWED at all is refused" "$D" "[$A]" "" refuse
check "no Cloudflare call at all" '.calls | length == 0'

run "the allowlist match ignores case" "Account.AuthorTools.net" "[$A]" "$KEEP"

run "a CNAME to a tunnel, before ours exists, is refused before anything is created" "$D" "[$THEIRS]" "[]" refuse
check "nothing written (no tunnel created, no ingress, no DNS)" "$no_writes"

COPY_TUN='[{"id":"tun-copy","name":"authortools-copy","ingress":[{"hostname":"ad-copy.authortools.net","service":"http://caddy:80"},{"service":"http_status:404"}]}]'
NAME_OVERRIDE="authortools-copy" run "TUNNEL_NAME naming another site's tunnel is refused" "$D" "[$A]" "$COPY_TUN" refuse
labels
logs "Got names the other site's host" '^    Got:      it serves ad-copy.authortools.net'
check "nothing written (Copy's ingress, account's A record)" "$no_writes"
check "Copy's tunnel still serves only ad-copy" '.tunnels[0].ingress[0].hostname == "ad-copy.authortools.net"'

OURS_TUN='[{"id":"tun-keep","name":"authortools-account","ingress":[{"hostname":"account-tunnel.authortools.net","service":"http://caddy:8080"},{"service":"http_status:404"}]}]'
run "our tunnel, already serving the test hostname, moves to the real one" "$D" "[$A]" "$OURS_TUN"
check "ingress now names account.authortools.net" '.tunnels[0].ingress[0].hostname == "account.authortools.net"'

# The example front door every site copies pins the name and allowed hosts as
# literals, never from .env (each site's own compose is checked the same way
# in its CI).
example="$here/../compose.example.yml"
if grep -q '^ *TUNNEL_NAME: [a-z0-9-]* ' "$example" && ! grep -q 'TUNNEL_NAME: *\${' "$example" \
   && grep -q '^ *TUNNEL_ALLOWED: [a-z.,-]* ' "$example" && ! grep -q 'TUNNEL_ALLOWED: *\${' "$example"; then
  pass "compose.example.yml pins TUNNEL_NAME and TUNNEL_ALLOWED as literals, not from .env"
else
  fail "compose.example.yml pins TUNNEL_NAME and TUNNEL_ALLOWED as literals"
fi

run "a CNAME to another tunnel is refused" "$D" "[$THEIRS]" "$KEEP" refuse
labels
logs "Next says how to take it over on purpose" '^    Next: .*TUNNEL_TAKEOVER=1'
check "nothing written (no ingress, no DNS)" "$no_writes"
check "their CNAME untouched" '[.records[] | select(.name == "account.authortools.net")][0].content == "tun-copy.cfargotunnel.com"'

EXTRA="TUNNEL_TAKEOVER=1" run "... unless TUNNEL_TAKEOVER=1" "$D" "[$THEIRS]" "$KEEP"
check "taken over, in place" '[.records[] | select(.name == "account.authortools.net")] | length == 1 and .[0].id == "c2" and .[0].content == "tun-keep.cfargotunnel.com"'

# DRY_RUN (AC-8): ship.sh --tunnel runs the new image this way before
# replacing the running connector.
run "dry run, live A + AAAA: says what it would do, changes nothing" "$D" "[$A,$AAAA]" "" dry0
check "nothing written (no tunnel, no delete, no DNS)" "$no_writes"
check "records untouched" '[.records[] | select(.name == "account.authortools.net")] | length == 2'
if grep -q "DRY RUN ok: would create tunnel 'authortools-account'" "$work/log"; then pass "says it would create the tunnel"; else fail "says it would create the tunnel"; sed 's/^/       /' "$work/log"; fi

run "dry run with our existing tunnel: would reuse it" "$D" "[$OURS]" "$KEEP" dry0
if grep -q "DRY RUN ok: would reuse tunnel tun-keep" "$work/log"; then pass "says it would reuse tun-keep"; else fail "says it would reuse tun-keep"; sed 's/^/       /' "$work/log"; fi
check "nothing written" "$no_writes"

run "dry run, typo'd DOMAIN (Malorie's tunnel-account): exits 3 with the reason" "tunnel-account.authortools.net" "[$A]" "" dry3
check "no Cloudflare call at all" '.calls | length == 0'
labels
logs "Got names the domain" "^    Got:      DOMAIN 'tunnel-account.authortools.net'$"
logs "Expected names the allowlist" "^    Expected: one of 'account.authortools.net,account-tunnel.authortools.net'$"

run "dry run, a CNAME to another tunnel: exits 3" "$D" "[$THEIRS]" "$KEEP" dry3
check "nothing written" "$no_writes"

EXTRA="CLOUDFLARE_API_TOKEN=" run "dry run with no Cloudflare values: would idle, exits 0" "$D" "[]" "" dry0
check "no Cloudflare call at all" '.calls | length == 0'

# Cloudflare not answering as expected (AC-59): every failure says
# Did / Expected / Got / Next and what this run had already written.
MOCK_FAIL="GET dns_records" run "dry run, DNS lookup fails: exits 4 with the reason" "$D" "[$A]" "" dry4
labels
logs "Got carries Cloudflare's error" "^    Got:      success false, errors .*mock failure for /zones/$ZONE_ID/dns_records"
logs "Next says the running connector was kept" '^    Next:     nothing was replaced'
check "nothing written" "$no_writes"

MOCK_FAIL="PUT configurations" run "ingress push fails after the tunnel is created: retries, So far says so" "$D" "[$A]" "" retry
labels
logs "So far names the created tunnel" "^    So far:   created tunnel 'authortools-account' \\(tun-"
logs "Next says it retries on its own" '^    Next:     nothing yet: it retries on its own'
check "DNS untouched" '[.records[] | select(.name == "account.authortools.net")][0].type == "A"'

MOCK_FAIL="GET token raw" run "token fetch answers garbage: retries, and the body never reaches the log" "$D" "[$A]" "$KEEP" retry
labels
logs "Got says it wasn't Cloudflare's JSON" "^    Got:      a response that isn't Cloudflare's JSON$"
if ! grep -q 'run-token' "$work/log"; then pass "the token call's body is never logged"; else fail "the token call's body is never logged"; sed 's/^/       /' "$work/log"; fi

# AC-64: Cloudflare's text is printed with printf '%s', not echo. Under dash
# (this test's sh) echo would turn \n into a newline and \c would cut it off.
MOCK_FAIL="PUT configurations bs" run "Cloudflare's error has backslashes: printed as sent" "$D" "[$A]" "$KEEP" retry
labels
if grep -F -- 'line1\nline2 C:\\temp\\c' "$work/log" | grep -q '^    Got:      success false, errors '; then pass "Got keeps Cloudflare's backslashes on one line"; else fail "Got keeps Cloudflare's backslashes on one line"; sed 's/^/       /' "$work/log"; fi
logs "Next still follows Got" '^    Next:     nothing yet: it retries on its own'

# AC-64: a write that lands but whose answer is lost. Got and So far say it
# may have landed; the next try finds the tunnel and doesn't make a second.
MOCK_FAIL="POST cfd_tunnel drop" run "tunnel created but the answer is lost: says so, then finds it" "$D" "[$A]"
logs "Got says the change may have landed" '^    Got:      no answer \(no connection, or nothing within 20 s\), so the change may have landed anyway$'
logs "So far says it may have been written" '^    So far:   maybe: creating the tunnel \(no clear answer came back; the next try checks Cloudflare first\)$'
check "exactly one tunnel created" '([.calls[] | select(.method == "POST" and (.path | endswith("/cfd_tunnel")))] | length == 1) and (.tunnels | length == 1)'
check "and the name points at it" "$one_cname"

# AC-64 (Errata's B1): the edge answers the create with its own HTML 504
# after the tunnel was made. An answer that can't be read is as good as none.
MOCK_FAIL="POST cfd_tunnel html504" run "tunnel created but the edge answers 504: says so, then finds it" "$D" "[$A]"
logs "Got says the change may have landed" "^    Got:      a response that isn't Cloudflare's JSON, so the change may have landed anyway$"
logs "So far says it may have been written" '^    So far:   maybe: creating the tunnel \(no clear answer came back; the next try checks Cloudflare first\)$'
check "exactly one tunnel created" '([.calls[] | select(.method == "POST" and (.path | endswith("/cfd_tunnel")))] | length == 1) and (.tunnels | length == 1)'

# AC-67: the create's reply can hold the tunnel's credentials, so a
# non-JSON answer to it is never echoed, only described.
MOCK_FAIL="POST cfd_tunnel html504" run "the create's garbled reply is described, never echoed" "$D" "[$A]"
logs "Got says it may have landed, without the body" "^    Got:      a response that isn't Cloudflare's JSON, so the change may have landed anyway$"
if ! grep -q '504 Gateway' "$work/log"; then pass "the create's body never reaches the log"; else fail "the create's body never reaches the log"; fi

# Cloudflare's own success false says nothing was written: no "maybe".
MOCK_FAIL="PUT configurations" run "ingress refused with Cloudflare's JSON: no maybe" "$D" "[$A]" "$KEEP" retry
if ! grep -q 'maybe:' "$work/log"; then pass "So far has no maybe for a clear refusal"; else fail "So far has no maybe for a clear refusal"; sed 's/^/       /' "$work/log"; fi

# AC-64: success true with a token that isn't a string is a failed fetch,
# not something to hand cloudflared.
MOCK_TOKEN=object run "the token comes back as an object: retries, never starts cloudflared" "$D" "[$A]" "$KEEP" retry
labels
logs "Got says it wasn't what was asked for" '^    Got:      success true, but without what was asked for$'
if ! grep -q 'run-token' "$work/log"; then pass "the token call's body is never logged"; else fail "the token call's body is never logged"; fi

MOCK_FAIL="PATCH always_use_https" run "Always Use HTTPS refused: warns with the four lines, still starts" "$D" "[$A]" "$KEEP"
logs "warns, not fatal" '^\[cf\] WARN: enabling Always Use HTTPS failed \(not fatal'
labels

# A/B (WR-137, WR-144 L4): on a fresh box both connectors start at once. B
# never creates the tunnel, so two creates can't make two of the one name.
EXTRA="TUNNEL_CREATE=0" run "the B connector with no tunnel yet: waits for A, never creates" "$D" "[$A]" "[]" retry
check "B created no tunnel" '[.calls[] | select(.method == "POST" and (.path | endswith("/cfd_tunnel")))] | length == 0'
check "B wrote nothing at all" "$no_writes"
if grep -q "waiting for the A connector" "$work/log"; then pass "B says it's waiting for A"; else fail "B says it's waiting for A"; sed 's/^/       /' "$work/log"; fi
EXTRA="TUNNEL_CREATE=0" run "the B connector once A has made the tunnel: joins it" "$D" "[$OURS]" "$KEEP"
check "B reused A's tunnel (no create)" '[.calls[] | select(.method == "POST" and (.path | endswith("/cfd_tunnel")))] | length == 0'
check "B left the CNAME pointing at that tunnel" "$one_cname"



# --- The zone and the inputs (PLAT-154) ------------------------------------
# A zone id from another zone used to surface as Cloudflare's bare
# "Authentication error". Now: refused by name, before any tunnel or DNS call.
MOCK_ZONE_NAME="soyarma.net" run "CF_ZONE_ID is another zone's: refused, naming the zone" "$D" "[$A]" "" refuse
labels
logs "Got names the zone it is" "^    Got:      zone $ZONE_ID is soyarma.net, not account.authortools.net's zone\$"
check "only the zone was read; no tunnel or DNS call" '[.calls[].path] == ["/zones/'"$ZONE_ID"'"]'
MOCK_ZONE_NAME="soyarma.net" run "the same as a dry run: exit 3" "$D" "[$A]" "" dry3

MOCK_ZONE_NAME="Authortools.NET." run "a zone name in any case, with a trailing dot, still matches" "$D" "[$A]"
check "DNS was written (the check passed)" "$one_cname"
MOCK_ZONE_NAME="account.authortools.net" run "DOMAIN equal to the zone itself: matches" "$D" "[$A]"
MOCK_ZONE_NAME="tools.net" run "a zone that's only a suffix of the name, not a parent: refused" "$D" "[$A]" "" refuse
logs "Got names the zone" "is tools.net, not account.authortools.net's zone"

MOCK_ZONE=forbidden run "the token can't read the zone (403, 10000): refused, saying so" "$D" "[$A]" "" refuse
labels
logs "Got says the token can't read the zone" "^    Got:      the token can't read zone $ZONE_ID \\(success false, errors .*10000"
logs "Next says to check the zone id and the token" "^    Next:     check CF_ZONE_ID in .env is the Zone ID"
check "nothing written" "$no_writes"
MOCK_ZONE=missing run "no zone with that id (7003): refused" "$D" "[$A]" "" refuse
MOCK_FAIL="GET zones/$ZONE_ID raw" run "the zone lookup answers garbage: retries" "$D" "[$A]" "" retry

ZONE_OVERRIDE="not-a-zone-id" run "a malformed CF_ZONE_ID: refused before any call" "$D" "[$A]" "" refuse
labels
logs "Got shows only the start and the length" "^    Got:      'not…', 13 characters \\(the rest hidden in case it's a token\\)\$"
if ! grep -q 'not-a-zone-id' "$work/log"; then pass "the whole value never reaches the log"; else fail "the whole value never reaches the log"; fi
check "no Cloudflare call at all" '.calls | length == 0'
ACCT_OVERRIDE="0123456789abcdef0123456789abcde" run "a CF_ACCOUNT_ID one digit short: refused" "$D" "[$A]" "" refuse
logs "Got counts the characters" "31 characters"
run "a DOMAIN that isn't a hostname: refused" "account..authortools.net" "[$A]" "" refuse
logs "Got shows the start and the length" "^    Got:      'acc…', 24 characters"
EXTRA="CLOUDFLARE_API_TOKEN=test-token" run "an API token pasted as the domain: refused, and never logged" "Xyz-AbCdEfGhIjKlMnOpQrStUvWxYz0123456789ab" "[$A]" "" refuse
if ! grep -qi 'AbCdEfGhIj' "$work/log"; then pass "the pasted token never reaches the log"; else fail "the pasted token never reaches the log"; sed 's/^/       /' "$work/log"; fi
check "no Cloudflare call at all" '.calls | length == 0'

ZONE_OVERRIDE="  FEDCBA9876543210FEDCBA9876543210
" ACCT_OVERRIDE=" 0123456789ABCDEF0123456789ABCDEF " run "ids with spaces, a newline and capitals still work" "  Account.AuthorTools.net.
" "[$A]"
check "DNS was written for the cleaned-up name" "$one_cname"

# --- Run-only mode (PLAT-151) ----------------------------------------------
# The box holds only its tunnel's run token. Nothing is provisioned, so no
# mock is needed: CF_API points at a closed port, and any call would show in
# the log as a failure. A run token is base64 of {"a","t","s"}.
TUN_ID="6ff3a2b1-1111-2222-3333-444455556666"
RT="$(printf '{"a":"acct","t":"%s","s":"c2VjcmV0LXNlY3JldA=="}' "$TUN_ID" | base64 -w0)"
RT_BARE="${RT%%=*}"   # the same token with its base64 padding cut off
# run_only NAME FILE_CONTENT|- EXPECT [start|refuse|dry0|dry3]; extra env in $EXTRA.
# "-" means no file at all. The API token must not be set (TOKEN_ENV= by default here).
run_only() {
  echo "$1"
  local expect="${3:-start}" limit=8 dry="" f="$work/run_token"
  case "$expect" in dry*) dry="DRY_RUN=1" ;; refuse) limit=3 ;; esac
  rm -f "$work/cf.args" "$work/cf.env" "$f"; rm -rf "$work/run"; mkdir -p "$work/run"
  [ "$2" != "-" ] && printf '%s' "$2" >"$f"
  env -u CLOUDFLARE_API_TOKEN CF_API="http://127.0.0.1:9" TUNNEL_RUN_TOKEN_FILE="$f" \
    TUNNEL_TOKEN_PATH="$work/run/tunnel/token" TUNNEL_TOKEN=stale-env-token ${EXTRA:-} \
    CLOUDFLARED_OUT="$work/cf" PATH="$work/bin:$PATH" $dry \
    timeout "$limit" sh "$entry" >"$work/log" 2>&1
  rc=$?
  case "$expect" in
    start)
      if [ "$rc" = 0 ] && [ -f "$work/cf.args" ]; then pass "starts cloudflared"; else fail "starts cloudflared (rc=$rc)"; sed 's/^/       /' "$work/log"; fi ;;
    refuse)
      if [ "$rc" = 124 ] && [ ! -f "$work/cf.args" ] && grep -q "REFUSED" "$work/log"; then pass "refuses, says why, and never starts cloudflared"; else fail "refuses (rc=$rc)"; sed 's/^/       /' "$work/log"; fi ;;
    dry*)
      want="${expect#dry}"
      if [ "$rc" = "$want" ] && [ ! -f "$work/cf.args" ]; then pass "dry run exits $want and never starts cloudflared"; else fail "dry run exits $want (rc=$rc)"; sed 's/^/       /' "$work/log"; fi ;;
  esac
  if ! grep -qE '\[cf\] (resolving|fetching|pushing|upserting|creating|enabling)|ERROR' "$work/log"; then pass "makes no Cloudflare API call"; else fail "makes no Cloudflare API call"; sed 's/^/       /' "$work/log"; fi
  if ! grep -qF "$RT_BARE" "$work/log" && ! grep -q 'c2VjcmV0' "$work/log"; then pass "the run token never reaches the log"; else fail "the run token never reaches the log"; fi
}

EXTRA="TUNNEL_NAME=confluence TUNNEL_ALLOWED=confluence.soyarma.net,rooms.soyarma.net" run_only "run-only: the run token alone starts the connector" "$RT"
if grep -q -- "run --token-file $work/run/tunnel/token\$" "$work/cf.args"; then pass "cloudflared gets the run token as --token-file"; else fail "cloudflared gets --token-file: $(cat "$work/cf.args")"; fi
if [ "$(cat "$work/run/tunnel/token" 2>/dev/null)" = "$RT" ]; then pass "the token file holds the run token"; else fail "the token file holds the run token"; fi
if [ "$(stat -c %a "$work/run/tunnel/token" 2>/dev/null)" = 400 ]; then pass "the token file is 0400"; else fail "the token file is 0400"; fi
if ! grep -q -E '^(TUNNEL_TOKEN|TUNNEL_TOKEN_FILE|TUNNEL_RUN_TOKEN_FILE|CLOUDFLARE_API_TOKEN|CLOUDFLARE_API_TOKEN_FILE)=' "$work/cf.env" && ! grep -qF "$RT_BARE" "$work/cf.env"; then
  pass "cloudflared's environment has no token and no token path"; else fail "cloudflared's environment has no token"; grep -E 'TOKEN' "$work/cf.env" | sed 's/^/       /'; fi
if ! grep -qF "$RT_BARE" "$work/cf.args"; then pass "the run token is not on cloudflared's command line"; else fail "the run token is not on cloudflared's command line"; fi
logs "says which tunnel, and that ingress and DNS are set centrally" "^\[cf\] run-only: tunnel $TUN_ID, from its run token\. No Cloudflare API calls"
logs "names the settings it doesn't use" '^\[cf\] run-only: not used here: TUNNEL_NAME TUNNEL_ALLOWED$'

run_only "run-only: a trailing newline, spaces and a wrapped paste are dropped" "  ${RT:0:20}
${RT:20}  
"
if [ "$(cat "$work/run/tunnel/token" 2>/dev/null)" = "$RT" ]; then pass "the token file holds the token without the whitespace"; else fail "the token file holds the token without the whitespace"; fi

run_only "run-only: the token without its base64 padding" "$RT_BARE"
if [ "$(cat "$work/run/tunnel/token" 2>/dev/null)" = "$RT_BARE" ]; then pass "cloudflared gets the token as written"; else fail "cloudflared gets the token as written"; fi

printf 'api-token\n' >"$work/api_token_too"
EXTRA="CLOUDFLARE_API_TOKEN_FILE=$work/api_token_too" run_only "run-only with an API token file too: refused (a box holds one kind)" "$RT" refuse
labels
logs "Got names both" '^    Got:      both: TUNNEL_RUN_TOKEN_FILE and CLOUDFLARE_API_TOKEN_FILE$'
logs "Next says to take the API token off the box" '^    Next:     a run-only box holds only its run token'
EXTRA="CLOUDFLARE_API_TOKEN=api-token" run_only "run-only with an API token in the environment: refused" "$RT" refuse
logs "Got names the environment" '^    Got:      both: TUNNEL_RUN_TOKEN_FILE and CLOUDFLARE_API_TOKEN \(in the environment\)$'
if ! grep -q 'api-token' "$work/log"; then pass "the API token never reaches the log"; else fail "the API token never reaches the log"; fi
EXTRA="CLOUDFLARE_API_TOKEN_FILE=$work/api_token_too" run_only "the same, as ship.sh --tunnel's dry run: exit 3" "$RT" dry3

run_only "run-only, no file: refused" - refuse
labels
logs "Got names the missing file" "^    Got:      no file at $work/run_token\$"
logs "Next says how to write it" '^    Next:     write the run token to secrets/tunnel_run_token'
run_only "run-only, no file, dry run: exit 3, so the running connector stays" - dry3

run_only "run-only, an empty file: refused" "
" refuse
logs "Got says it's empty" "is empty\$"

run_only "run-only, an API token pasted into the run token file: refused" "Xyz-AbCdEfGhIjKlMnOpQrStUvWxYz0123456789ab" refuse
logs "Got says it isn't a run token" "doesn't hold a tunnel run token"
if ! grep -q 'Xyz-AbCdEf' "$work/log"; then pass "what was in the file never reaches the log"; else fail "what was in the file never reaches the log"; fi

run_only "run-only, a cut-off paste: refused" "${RT:0:30}" refuse
logs "Got says it isn't a run token" "doesn't hold a tunnel run token"

WRONG="$(printf '{"a":"acct","t":"%s"}' "$TUN_ID" | base64 -w0)"
run_only "run-only, JSON with no secret: refused" "$WRONG" refuse

if [ "$(id -u)" != 0 ]; then
  echo "run-only, a file this user can't read: refused"
  rm -f "$work/cf.args"; rm -rf "$work/run"; mkdir -p "$work/run"
  printf '%s' "$RT" >"$work/run_token"; chmod 000 "$work/run_token"
  env -u CLOUDFLARE_API_TOKEN TUNNEL_RUN_TOKEN_FILE="$work/run_token" TUNNEL_TOKEN_PATH="$work/run/tunnel/token" \
    CLOUDFLARED_OUT="$work/cf" PATH="$work/bin:$PATH" timeout 3 sh "$entry" >"$work/log" 2>&1
  rc=$?
  if [ "$rc" = 124 ] && [ ! -f "$work/cf.args" ] && grep -q "REFUSED" "$work/log"; then pass "refuses, and never starts cloudflared"; else fail "refuses (rc=$rc)"; sed 's/^/       /' "$work/log"; fi
  logs "Got says it can't be read" "can't read it"
  chmod 600 "$work/run_token"
fi

run_only "run-only dry run: says which tunnel it would run, exits 0" "$RT" dry0
logs "says it would run the tunnel" "^\[cf\] DRY RUN ok: would run tunnel $TUN_ID from its run token \(run-only\)\$"

# The health check's failure output (Docker keeps it in .State.Health).
echo "health check"
# KS-31: the API token from a file, never the environment.
printf 'test-token\n' >"$work/api_token"   # with the file's own newline, as the runbook writes it
TOKEN_ENV="CLOUDFLARE_API_TOKEN_FILE=$work/api_token" run "the API token from CLOUDFLARE_API_TOKEN_FILE: provisions and starts" "$D" "[$A]"
check "Cloudflare was called (with the file's token)" '[.calls[] | select(.method == "PUT")] | length > 0'
if ! grep -q 'test-token' "$work/cf.env" && ! grep -q -E '^CLOUDFLARE_API_TOKEN(_FILE)?=' "$work/cf.env"; then pass "cloudflared never sees the file's token or its path"; else fail "cloudflared never sees the file's token or its path"; fi
if ! grep -q 'test-token' "$work/log"; then pass "the file's token is never logged"; else fail "the file's token is never logged"; fi

TOKEN_ENV="CLOUDFLARE_API_TOKEN_FILE=$work/missing_token" run "CLOUDFLARE_API_TOKEN_FILE names no file: refused, not idle" "$D" "[$A]" "[]" refuse
labels
logs "Got: names the missing file" "^    Got:      no file at $work/missing_token"
logs "Next: says how to write it" '^    Next:     write the token to secrets/cloudflare_api_token'
check "nothing written at Cloudflare" "$no_writes"
TOKEN_ENV="CLOUDFLARE_API_TOKEN_FILE=$work/missing_token" run "the same, as ship.sh --tunnel's dry run: exit 3, so the running connector stays" "$D" "[$A]" "[]" dry3

: >"$work/empty_token"
TOKEN_ENV="CLOUDFLARE_API_TOKEN_FILE=$work/empty_token" run "an empty token file: refused" "$D" "[$A]" "[]" refuse
logs "Got: says it's empty" "^    Got:      $work/empty_token is empty"

if [ "$(id -u)" != 0 ]; then
  printf 'x\n' >"$work/locked_token"; chmod 000 "$work/locked_token"
  TOKEN_ENV="CLOUDFLARE_API_TOKEN_FILE=$work/locked_token" run "a token file this user can't read: refused" "$D" "[$A]" "[]" refuse
  logs "Got: says it can't be read" "can't read it"
fi

echo "no account, zone or domain, and no token file: idles (a box without a tunnel)"
TOKEN_ENV="CLOUDFLARE_API_TOKEN_FILE=$work/missing_token" CF_ACCOUNT_ID= DOMAIN= DRY_RUN=1 timeout 4 sh "$entry" >"$work/log" 2>&1; rc=$?
if [ "$rc" = 0 ] && grep -q "would idle" "$work/log"; then pass "dry run: would idle"; else fail "dry run: would idle (rc=$rc)"; sed 's/^/       /' "$work/log"; fi

hc="$here/../healthcheck.sh"
mkdir -p "$work/hc"
printf '#!/bin/sh\nexit 7\n' >"$work/hc/curl"; chmod +x "$work/hc/curl"
PATH="$work/hc:$PATH" sh "$hc" >"$work/log" 2>&1; rc=$?
if [ "$rc" = 1 ]; then pass "no answer: unhealthy"; else fail "no answer: unhealthy (rc=$rc)"; fi
labels
logs "Got: no answer, with curl's exit" '^    Got:      no answer \(curl exit 7\)'
printf '#!/bin/sh\nprintf 503\n' >"$work/hc/curl"
PATH="$work/hc:$PATH" sh "$hc" >"$work/log" 2>&1; rc=$?
if [ "$rc" = 1 ]; then pass "503: unhealthy"; else fail "503: unhealthy (rc=$rc)"; fi
logs "Got: HTTP 503" '^    Got:      HTTP 503 '
printf '#!/bin/sh\nprintf 200\n' >"$work/hc/curl"
PATH="$work/hc:$PATH" sh "$hc" >"$work/log" 2>&1; rc=$?
if [ "$rc" = 0 ] && [ ! -s "$work/log" ]; then pass "200: healthy, silent"; else fail "200: healthy, silent (rc=$rc)"; sed 's/^/       /' "$work/log"; fi

echo
if [ "$fails" = 0 ]; then echo "provision: all passed"; else echo "provision: $fails failed"; exit 1; fi
