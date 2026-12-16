#!/bin/sh
# The Cloudflare tunnel connector, in its own container: the fleet's shared
# tunnel image (standards:tunnel, PLAT-107). Every Linode site runs this
# image, by version and digest, as an A/B pair (compose.example.yml), and
# rolls it with frontdoor.sh. Site differences are settings, never a fork.
#
# Given an API token, this provisions the whole front door from inside the
# container: create the named tunnel, push its ingress, upsert the DNS record,
# then run the connector. No Zero Trust dashboard steps, no credentials file,
# no tunnel token to copy anywhere. Idempotent — an existing tunnel and DNS
# record are reused and updated, so a second `up` is a no-op.
#
# Why its own container (learned on Write): cloudflared used to be a
# backgrounded child of Caddy's entrypoint, so when it died Caddy kept the
# container "up" and nothing restarted it, and when Cloudflare's API hiccupped
# at boot the one provisioning attempt failed and the box served locally,
# forever, with no alarm. Here provisioning retries with backoff until
# Cloudflare answers, cloudflared is PID 1 so its exit is the container's exit
# and Docker's `restart: unless-stopped` brings it back, and the HEALTHCHECK
# asks cloudflared itself (/ready on its metrics port) whether it holds a
# connection to the edge, so `docker compose ps` shows the tunnel's state
# apart from Caddy's.
#
# Two modes:
#   - run-only (PLAT-151, the target: standards:tunnel, PLAT-146 C): the box
#     holds only its tunnel's run token, in TUNNEL_RUN_TOKEN_FILE. Nothing is
#     provisioned and no Cloudflare API call is made; the tunnel, its ingress
#     and its DNS are made centrally (Prime), and this only runs the
#     connector. See "Run-only mode" below.
#   - provisioning (today's): the box holds an API token and makes its own
#     tunnel, ingress and DNS, as described in the rest of this header.
# A box sets one or the other, never both.
#
# Required: CF_ACCOUNT_ID, CF_ZONE_ID, DOMAIN, and the API token. With any of
# the first three blank this idles — a laptop run has no tunnel and nothing to
# restart — and the health check reports fine.
# The API token comes from a file, CLOUDFLARE_API_TOKEN_FILE (the compose
# secret cloudflare_api_token, at /run/secrets/cloudflare_api_token; platform.json
# lists it under secret_files), so it's never in the container's
# environment, `docker inspect` or `compose config` (KS-31, from Keystone's
# KS-29 review). CLOUDFLARE_API_TOKEN in the environment still works for a
# laptop or a test run with no file. With the other three set and no token, it
# refuses rather than idles, so ship.sh --tunnel's dry run keeps the running
# connector instead of replacing it with an idle one.
# Required with them: TUNNEL_ALLOWED (see the guard below).
# Required with them: TUNNEL_NAME (pinned in compose; no default, so a
# missing one is refused rather than guessed).
# Optional: CADDY_SVC (default http://caddy:8080), TUNNEL_TAKEOVER, and
# TUNNEL_CREATE=0 on the B connector of a pair (it waits for A to create the
# tunnel rather than racing it).
#
# The token needs three permissions:
#   Account > Cloudflare Tunnel > Edit
#   Zone    > DNS              > Edit
#   Zone    > Zone Settings    > Edit   (only for Always Use HTTPS; optional)
#
# Hardening (AC-7, from the review finding
# tunnel:connector-keeps-cloudflare-api-token):
#   - The API token never reaches cloudflared: it is unset before the exec,
#     and curl reads it from stdin, not its command line.
#   - The run token goes to cloudflared as --token-file, a 0600 file on the
#     container's tmpfs, so it isn't in the process list or cloudflared's
#     environment (KS-31).
#   - The container runs as an unprivileged user, read-only, with no
#     capabilities (the compose file's tunnel service; KS-31).
#   - DOMAIN must be in TUNNEL_ALLOWED, a list set in the compose file, not in
#     .env, so a typo in .env can't point the tunnel (and its DNS takeover)
#     at another site.
#   - TUNNEL_NAME is pinned in the compose file too. An existing tunnel
#     whose ingress names a host outside TUNNEL_ALLOWED is another site's,
#     and is refused rather than reconfigured.
#   - A CNAME that already points somewhere other than this tunnel (another
#     tunnel, another service) is left alone unless TUNNEL_TAKEOVER=1.
#   - All of these are checked before the first write (tunnel creation
#     included), so a refusal changes nothing at Cloudflare.
# A refusal is final: the container stops, says why, and stays unhealthy
# until the setting is fixed, rather than retrying something that can't
# succeed.
#
# Every failure says Did / Expected / Got / Next, then So far: what this
# run has already written at Cloudflare (Malorie's rule, AC-56/AC-59).
#
# DRY_RUN=1 (AC-8): run every check, print what would happen, and exit
# before the first write: 0 = would provision, 3 = would refuse (the reason
# is printed), 4 = couldn't check (Cloudflare didn't answer as expected).
# ship.sh --tunnel runs the new image this way before replacing the running
# connector, so a refusal never takes the site off the tunnel.

# Overridable only so tunnel/test/provision.sh can point it at a mock.
CF_API="${CF_API:-https://api.cloudflare.com/client/v4}"
TUNNEL_NAME="${TUNNEL_NAME:-}"
# Caddy is the next container over, on the compose network. Each site sets
# CADDY_SVC in its compose file to its Caddy's tunnel-only listener (never
# published on the host); in an A/B pair each connector reaches its own
# Caddy under the same name, through its own network (compose.example.yml).
CADDY_SVC="${CADDY_SVC:-http://caddy:8080}"
# cloudflared's metrics port, loopback only; /ready there is the health check.
METRICS="127.0.0.1:2000"
# Where the run token is written for cloudflared's --token-file: the container's
# tmpfs (the compose file mounts /run), never the image or a volume.
TOKEN_FILE="${TUNNEL_TOKEN_PATH:-/run/tunnel/token}"

api() {
  # api METHOD PATH [JSON_BODY]
  # Bounded, so a hung API call becomes a failed attempt and a retry rather
  # than a container that never starts. The Authorization header comes in on
  # stdin as a curl config line, so the token never sits in curl's argv.
  if [ -n "$3" ]; then
    printf 'header = "Authorization: Bearer %s"\n' "$CLOUDFLARE_API_TOKEN" \
      | curl -s --max-time 20 -K - -X "$1" -H "Content-Type: application/json" --data "$3" "${CF_API}${2}"
  else
    printf 'header = "Authorization: Bearer %s"\n' "$CLOUDFLARE_API_TOKEN" \
      | curl -s --max-time 20 -K - -X "$1" "${CF_API}${2}"
  fi
}

# What this run has written at Cloudflare so far, for So far.
SO_FAR="nothing written at Cloudflare"
wrote() { if [ "$SO_FAR" = "nothing written at Cloudflare" ]; then SO_FAR="$*"; else SO_FAR="$SO_FAR; $*"; fi; }

# dgen LABEL DID EXPECTED GOT NEXT: the four lines, then So far.
dgen() {
  printf '%s\n    Did:      %s\n    Expected: %s\n    Got:      %s\n    Next:     %s\n    So far:   %s\n' "$1" "$2" "$3" "$4" "$5" "$SO_FAR"
}

# cf_got RESPONSE [quiet|write|quiet-write]: what Cloudflare sent back, for
# Got. quiet-write: a write whose reply holds a secret (the tunnel create
# returns its credentials), so its body is never echoed either (AC-67). quiet
# never echoes the body (the token call's answer would hold the run token).
# write: no answer to a write doesn't mean it didn't land. Cloudflare's text
# goes out through printf '%s', never echo, which under dash or busybox would
# turn its backslashes into newlines or cut the line short.
cf_got() {
  if [ -z "$1" ]; then
    case "$2" in *write*) printf '%s\n' "no answer (no connection, or nothing within 20 s), so the change may have landed anyway" ;;
    *)
    printf '%s\n' "no answer (no connection, or nothing within 20 s)" ;; esac
    return
  fi
  case "$(printf '%s' "$1" | jq -r '.success' 2>/dev/null)" in
    true)
      case "$2" in *write*) printf '%s\n' "success true, but without what was asked for, so the change may have landed" ;;
      *) printf '%s\n' "success true, but without what was asked for" ;; esac ;;
    false)
      errs=$(printf '%s' "$1" | jq -c '.errors // []' 2>/dev/null)
      if [ "$errs" != "[]" ]; then printf '%s\n' "success false, errors ${errs}"; else printf '%s\n' "success false, with no errors listed"; fi ;;
    *)
      if [ "$2" = quiet ]; then printf '%s\n' "a response that isn't Cloudflare's JSON"
      elif [ "$2" = quiet-write ]; then printf '%s\n' "a response that isn't Cloudflare's JSON, so the change may have landed anyway"
      elif [ "$2" = write ]; then printf '%s\n' "a response that isn't Cloudflare's JSON, so the change may have landed anyway: $(printf '%s' "$1" | head -c 160 | tr '\n' ' ')"
      else printf '%s\n' "a response that isn't Cloudflare's JSON: $(printf '%s' "$1" | head -c 160 | tr '\n' ' ')"; fi ;;
  esac
}

# What to do about a failed call: a dry run (ship.sh --tunnel's preflight)
# stops and leaves the running connector alone; a real run retries.
retry_next() {
  if [ "$DRY_RUN" = "1" ]; then
    printf '%s\n' "nothing was replaced: ship.sh --tunnel keeps the running connector. Run ./deploy/ship.sh --tunnel again once Cloudflare answers; if it keeps failing, check the token has the permissions listed at the top of tunnel/entrypoint.sh."
  else
    printf '%s\n' "nothing yet: it retries on its own, backing off to every 5 minutes, and every step is safe to repeat. If it keeps failing, check the token has the permissions listed at the top of tunnel/entrypoint.sh and that Cloudflare's API is up."
  fi
}

# call_failed WHAT DID EXPECTED RESPONSE [quiet|write]: a Cloudflare call
# that didn't answer as expected (retryable). A write may still have landed
# unless Cloudflare's own JSON says success false: no answer, an edge's 502
# or 504 page, a body cut off at 20 s, or success true without what was
# asked for. So far says so; the next try looks before it writes.
call_failed() {
  case "$5" in *write*) is_write=1 ;; *) is_write=0 ;; esac
  if [ "$is_write" = 1 ] && [ "$(printf '%s' "$4" | jq -r '.success' 2>/dev/null)" != "false" ]; then
    wrote "maybe: $1 (no clear answer came back; the next try checks Cloudflare first)"
  fi
  dgen "[cf] ERROR: $1 failed." "$2" "$3" "$(cf_got "$4" "$5")" "$(retry_next)"
}

# Stop for good: say why, then wait without a tunnel. No /run/tunnel-idle,
# so the health check (no /ready) reports unhealthy and `docker compose ps`
# and `ship.sh --tunnel` show it. A refusal comes before this
# attempt's first write, but So far is kept across retries, so after a
# retry it names what earlier attempts wrote.
# refuse WHAT DID EXPECTED GOT NEXT
refuse() {
  rm -f /run/tunnel-idle 2>/dev/null
  dgen "[cf] REFUSED: $1 failed." "$2" "$3" "$4" "$5"
  [ "$DRY_RUN" = "1" ] && exit 3
  echo "[cf] not provisioning anything; fix the setting and recreate the container"
  unset CLOUDFLARE_API_TOKEN
  exec tail -f /dev/null
}

# in_allowed NAME: is NAME (lower case) one of TUNNEL_ALLOWED's names?
in_allowed() {
  for name in $(printf '%s' "${TUNNEL_ALLOWED:-}" | tr 'A-Z,' 'a-z '); do
    [ "$name" = "$1" ] && return 0
  done
  return 1
}

# provision_tunnel returns 0 when done, 1 to retry (Cloudflare didn't answer
# as expected), 2 to refuse (retrying can't help; REF_WHAT, REF_DID,
# REF_EXP, REF_GOT and REF_NEXT say why).
provision_tunnel() {
  # Every check runs before anything is written: look up the tunnel (it may
  # not exist yet) and the DNS name, refuse if either belongs to someone
  # else, and only then create, configure and point.
  # PLAT-154: the zone id must be DOMAIN's zone. A zone id from another zone
  # (soyarma.net's on an authortools.net box) used to fail later with only
  # Cloudflare's "Authentication error", which reads like a token problem.
  echo "[cf] checking zone ${CF_ZONE_ID}..."
  ZONE=$(api GET "/zones/${CF_ZONE_ID}")
  if [ "$(printf '%s' "$ZONE" | jq -r '.success' 2>/dev/null)" != "true" ]; then
    # Authentication error (10000), unauthorized (9109), or no such zone for
    # this id (7003, 7000, 1001): retrying can't help.
    if printf '%s' "$ZONE" | jq -e '.success == false and ([.errors[]?.code] | any(. == 10000 or . == 9109 or . == 7003 or . == 7000 or . == 1001))' >/dev/null 2>&1; then
      REF_WHAT="reading zone ${CF_ZONE_ID}"
      REF_DID="GET /zones/${CF_ZONE_ID}"
      REF_EXP="the zone ${DOMAIN} is in"
      REF_GOT="the token can't read zone ${CF_ZONE_ID} ($(cf_got "$ZONE"))"
      REF_NEXT="check CF_ZONE_ID in .env is the Zone ID of the zone ${DOMAIN} is in (the zone's Overview page, right-hand column), and that the token has Zone > DNS > Edit on that zone, then run ./deploy/ship.sh --tunnel."
      return 2
    fi
    call_failed "reading the zone" "GET /zones/${CF_ZONE_ID}" "success true, with the zone's name" "$ZONE"
    return 1
  fi
  ZONE_NAME=$(printf '%s' "$ZONE" | jq -r '.result.name // empty' | tr 'A-Z' 'a-z')
  ZONE_NAME="${ZONE_NAME%.}"
  if [ -z "$ZONE_NAME" ]; then
    call_failed "reading the zone" "GET /zones/${CF_ZONE_ID}" "success true, with the zone's name" "$ZONE"
    return 1
  fi
  case "$DOMAIN" in
    "$ZONE_NAME"|*."$ZONE_NAME") ;;
    *)
      REF_WHAT="checking CF_ZONE_ID is ${DOMAIN}'s zone"
      REF_DID="GET /zones/${CF_ZONE_ID}"
      REF_EXP="the zone ${DOMAIN} is in"
      REF_GOT="zone ${CF_ZONE_ID} is ${ZONE_NAME}, not ${DOMAIN}'s zone"
      REF_NEXT="CF_ZONE_ID in .env belongs to ${ZONE_NAME}. Put the Zone ID of the zone ${DOMAIN} is in there instead (the zone's Overview page in the Cloudflare dashboard, right-hand column), then run ./deploy/ship.sh --tunnel."
      return 2 ;;
  esac
  printf '%s\n' "[cf] zone: ${ZONE_NAME}"

  echo "[cf] resolving tunnel '${TUNNEL_NAME}'..."
  TUNNELS=$(api GET "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel?name=${TUNNEL_NAME}&is_deleted=false")
  [ "$(printf '%s' "$TUNNELS" | jq -r '.success' 2>/dev/null)" = "true" ] || { call_failed "looking up the tunnel" "GET /accounts/…/cfd_tunnel?name=${TUNNEL_NAME}" "success true, with the tunnel or an empty list" "$TUNNELS"; return 1; }
  TUNNEL_ID=$(printf '%s' "$TUNNELS" | jq -r '.result[0].id // empty')

  RECS=$(api GET "/zones/${CF_ZONE_ID}/dns_records?name=${DOMAIN}&per_page=100")
  [ "$(printf '%s' "$RECS" | jq -r '.success' 2>/dev/null)" = "true" ] || { call_failed "looking up DNS" "GET /zones/…/dns_records?name=${DOMAIN}" "success true, with the name's records (or none)" "$RECS"; return 1; }
  # A CNAME on the name must already point at this tunnel. With no tunnel
  # yet, any CNAME there is someone else's.
  TARGET=""
  [ -n "$TUNNEL_ID" ] && TARGET="${TUNNEL_ID}.cfargotunnel.com"
  FOREIGN=$(printf '%s' "$RECS" | jq -r --arg t "$TARGET" \
    '[.result[] | select(.type == "CNAME" and .content != $t)][0].content // empty')
  if [ -n "$FOREIGN" ] && [ "$TUNNEL_TAKEOVER" != "1" ]; then
    REF_WHAT="checking who owns ${DOMAIN}"
    REF_DID="read ${DOMAIN}'s DNS records"
    REF_EXP="no CNAME, or a CNAME to this tunnel (${TARGET:-not created yet})"
    REF_GOT="a CNAME to ${FOREIGN}, another tunnel or service"
    REF_NEXT="if ${DOMAIN} really should move to this tunnel, set TUNNEL_TAKEOVER=1 in .env, run ./deploy/ship.sh --tunnel, then take the line out again. If not, DOMAIN in .env is wrong: fix it and run ./deploy/ship.sh --tunnel."
    return 2
  fi

  if [ -n "$TUNNEL_ID" ]; then
    # An existing tunnel must only ever have served this deployment's names.
    # Anything else means TUNNEL_NAME points at another site's tunnel, and
    # pushing our ingress would take that site down.
    CONF=$(api GET "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel/${TUNNEL_ID}/configurations")
    [ "$(printf '%s' "$CONF" | jq -r '.success' 2>/dev/null)" = "true" ] || { call_failed "reading the tunnel's ingress" "GET /accounts/…/cfd_tunnel/${TUNNEL_ID}/configurations" "success true, with its ingress (or none yet)" "$CONF"; return 1; }
    for host in $(printf '%s' "$CONF" | jq -r '.result.config.ingress // [] | .[].hostname // empty' | tr 'A-Z' 'a-z'); do
      if ! in_allowed "$host"; then
        REF_WHAT="checking tunnel '${TUNNEL_NAME}' is this site's"
        REF_DID="read the ingress of tunnel '${TUNNEL_NAME}' (${TUNNEL_ID})"
        REF_EXP="only names in TUNNEL_ALLOWED (${TUNNEL_ALLOWED})"
        REF_GOT="it serves ${host}, so it belongs to another site"
        REF_NEXT="TUNNEL_NAME points at another site's tunnel. Put back this site's TUNNEL_NAME under the tunnel service in the compose file (git diff shows the change), then run ./deploy/ship.sh --tunnel. Leave the other tunnel alone."
        return 2
      fi
    done
  fi

  # Everything above only read. A dry run stops here.
  if [ "$DRY_RUN" = "1" ]; then
    if [ -n "$TUNNEL_ID" ]; then what="reuse tunnel ${TUNNEL_ID}"; else what="create tunnel '${TUNNEL_NAME}'"; fi
    echo "[cf] DRY RUN ok: would ${what}, point ingress ${DOMAIN} -> ${CADDY_SVC}, and make ${DOMAIN} its CNAME"
    exit 0
  fi

  if [ -z "$TUNNEL_ID" ] && [ "${TUNNEL_CREATE:-1}" = "0" ]; then
    # The B connector of an A/B pair never creates the tunnel (Write's
    # WR-144 L4): on a fresh box both connectors start at once, and two
    # creates would make two tunnels of the one name. It waits for A.
    echo "[cf] tunnel '${TUNNEL_NAME}' doesn't exist yet; waiting for the A connector to create it"
    return 1
  fi
  if [ -z "$TUNNEL_ID" ]; then
    echo "[cf] creating tunnel '${TUNNEL_NAME}'..."
    RESP=$(api POST "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel" \
      "{\"name\":\"${TUNNEL_NAME}\",\"config_src\":\"cloudflare\"}")
    TUNNEL_ID=$(printf '%s' "$RESP" | jq -r '.result.id // empty')
    if [ -z "$TUNNEL_ID" ]; then
      call_failed "creating the tunnel" "POST /accounts/…/cfd_tunnel with name '${TUNNEL_NAME}'" "success true, with the new tunnel's id" "$RESP" quiet-write
      return 1
    fi
    wrote "created tunnel '${TUNNEL_NAME}' (${TUNNEL_ID})"
  fi
  printf '%s\n' "[cf] tunnel id: ${TUNNEL_ID}"
  TARGET="${TUNNEL_ID}.cfargotunnel.com"

  echo "[cf] fetching run token..."
  RESP=$(api GET "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel/${TUNNEL_ID}/token")
  RUN_TOKEN=$(printf '%s' "$RESP" | jq -r '.result | strings' 2>/dev/null)
  [ -n "$RUN_TOKEN" ] || { call_failed "fetching the run token" "GET /accounts/…/cfd_tunnel/${TUNNEL_ID}/token" "success true, with the token" "$RESP" quiet; return 1; }
  RESP=

  echo "[cf] pushing ingress: ${DOMAIN} -> ${CADDY_SVC}"
  RESP=$(api PUT "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel/${TUNNEL_ID}/configurations" \
    "{\"config\":{\"ingress\":[{\"hostname\":\"${DOMAIN}\",\"service\":\"${CADDY_SVC}\"},{\"service\":\"http_status:404\"}]}}")
  [ "$(printf '%s' "$RESP" | jq -r '.success' 2>/dev/null)" = "true" ] || { call_failed "pushing the ingress" "PUT /accounts/…/cfd_tunnel/${TUNNEL_ID}/configurations (${DOMAIN} -> ${CADDY_SVC})" "success true" "$RESP" write; return 1; }
  wrote "ingress ${DOMAIN} -> ${CADDY_SVC}"

  # Any A/AAAA record of that name is taken over: account used to be an A
  # record pointing straight at the box (orange cloud), and a CNAME cannot be
  # created beside it, but an overwrite (PUT) may change the type. A CNAME
  # also cannot sit beside any *other* A or AAAA record (a second A, an
  # AAAA), so those are deleted first. That is safe while the kept record
  # still points at the box: the edge keeps reaching the origin through it
  # until the PUT turns it into the tunnel.
  echo "[cf] upserting DNS ${DOMAIN} -> ${TARGET}"
  # Keep a CNAME if there is one (a rerun), else the first A, else the first AAAA.
  REC_ID=$(printf '%s' "$RECS" | jq -r '
    [.result[] | select(.type == "CNAME")][0].id
    // [.result[] | select(.type == "A")][0].id
    // [.result[] | select(.type == "AAAA")][0].id
    // empty')
  for OTHER in $(printf '%s' "$RECS" | jq -r --arg keep "$REC_ID" \
      '.result[] | select((.type == "A" or .type == "AAAA") and .id != $keep) | .id'); do
    printf '%s\n' "[cf] deleting conflicting record ${OTHER}"
    RESP=$(api DELETE "/zones/${CF_ZONE_ID}/dns_records/${OTHER}")
    [ "$(printf '%s' "$RESP" | jq -r '.success' 2>/dev/null)" = "true" ] || { call_failed "deleting record ${OTHER}" "DELETE /zones/…/dns_records/${OTHER} (an A or AAAA a CNAME can't sit beside)" "success true" "$RESP" write; return 1; }
    wrote "deleted DNS record ${OTHER}"
  done
  DNS_DATA="{\"type\":\"CNAME\",\"name\":\"${DOMAIN}\",\"content\":\"${TARGET}\",\"proxied\":true}"
  if [ -z "$REC_ID" ]; then
    how="POST /zones/…/dns_records (a new CNAME ${DOMAIN} -> ${TARGET})"
    RESP=$(api POST "/zones/${CF_ZONE_ID}/dns_records" "$DNS_DATA")
  else
    how="PUT /zones/…/dns_records/${REC_ID} (${DOMAIN} becomes a CNAME to ${TARGET})"
    RESP=$(api PUT "/zones/${CF_ZONE_ID}/dns_records/${REC_ID}" "$DNS_DATA")
  fi
  [ "$(printf '%s' "$RESP" | jq -r '.success' 2>/dev/null)" = "true" ] || { call_failed "pointing DNS at the tunnel" "$how" "success true" "$RESP" write; return 1; }
  wrote "DNS ${DOMAIN} -> ${TARGET}"

  echo "[cf] enabling Always Use HTTPS (edge http->https redirect)..."
  RESP=$(api PATCH "/zones/${CF_ZONE_ID}/settings/always_use_https" "{\"value\":\"on\"}")
  if [ "$(printf '%s' "$RESP" | jq -r '.success' 2>/dev/null)" = "true" ]; then
    echo "[cf] Always Use HTTPS: on"
  else
    dgen "[cf] WARN: enabling Always Use HTTPS failed (not fatal; carrying on)." \
      "PATCH /zones/…/settings/always_use_https to on" "success true" "$(cf_got "$RESP")" \
      "give the token Zone > Zone Settings > Edit, or turn on Always Use HTTPS in the dashboard (SSL/TLS > Edge Certificates). The tunnel works without it; Caddy still redirects http."
  fi

  echo "[cf] provisioned."
}

# The API token: from CLOUDFLARE_API_TOKEN_FILE when it's set, else from the
# environment (a laptop or test run). Either way it ends up a plain shell
# variable, never exported, so nothing this script starts inherits it.
api_token_problem=""
if [ -n "${CLOUDFLARE_API_TOKEN_FILE:-}" ]; then
  if [ ! -e "$CLOUDFLARE_API_TOKEN_FILE" ]; then
    api_token_problem="no file at ${CLOUDFLARE_API_TOKEN_FILE}"
  elif ! tok=$(cat "$CLOUDFLARE_API_TOKEN_FILE" 2>/dev/null); then
    api_token_problem="${CLOUDFLARE_API_TOKEN_FILE} exists but this container's user (uid $(id -u)) can't read it"
  else
    tok=$(printf '%s' "$tok" | tr -d '\r\n')
    [ -n "$tok" ] || api_token_problem="${CLOUDFLARE_API_TOKEN_FILE} is empty"
  fi
else
  tok="${CLOUDFLARE_API_TOKEN:-}"
fi
unset CLOUDFLARE_API_TOKEN
CLOUDFLARE_API_TOKEN="${tok:-}"
tok=

# start_connector: hand cloudflared the run token in RUN_TOKEN and become it.
# exec: cloudflared is PID 1, so its exit is the container's exit and Docker
# restarts it (and re-runs this script, which is idempotent). cloudflared
# reconnects through network trouble on its own; this covers the rest.
# It gets only the run token, from a 0400 file on the tmpfs (--token-file),
# never in its environment or argv, and never the API token or the account and
# zone ids. TUNNEL_TOKEN must not be set at all: cloudflared prefers it to the
# file.
start_connector() {
  echo "[cf] starting connector..."
  CLOUDFLARE_API_TOKEN=
  unset CLOUDFLARE_API_TOKEN CLOUDFLARE_API_TOKEN_FILE CF_ACCOUNT_ID CF_ZONE_ID TUNNEL_TOKEN TUNNEL_TOKEN_FILE TUNNEL_RUN_TOKEN_FILE
  mkdir -p "$(dirname "$TOKEN_FILE")" || refuse "writing the run token" "mkdir -p $(dirname "$TOKEN_FILE")" \
    "a folder on the container's tmpfs" "mkdir failed" "check the tunnel service's tmpfs for /run in the compose file, then run ./deploy/ship.sh --tunnel."
  rm -f "$TOKEN_FILE" 2>/dev/null
  ( umask 077; printf '%s' "$RUN_TOKEN" >"$TOKEN_FILE" && chmod 0400 "$TOKEN_FILE" ) || refuse "writing the run token" "write $TOKEN_FILE" \
    "a 0400 file on the container's tmpfs" "the write failed" "check the tunnel service's tmpfs for /run in the compose file, then run ./deploy/ship.sh --tunnel."
  RUN_TOKEN=
  # --grace-period: on SIGTERM cloudflared drains its requests for up to 30 s
  # (compose gives it stop_grace_period: 40s), so frontdoor.sh can replace one
  # connector of an A/B pair while the other serves.
  exec cloudflared tunnel --no-autoupdate --grace-period 30s --metrics "$METRICS" run --token-file "$TOKEN_FILE"
}

# --- Run-only mode (PLAT-151) ---------------------------------------------
#
# TUNNEL_RUN_TOKEN_FILE names a file holding the tunnel's run token (the
# compose secret tunnel_run_token, at /run/secrets/tunnel_run_token). That
# token can run this one tunnel and do nothing else at Cloudflare: it can't
# read or change ingress, DNS or any other tunnel. So in this mode:
#   - a box that also has an API token (CLOUDFLARE_API_TOKEN_FILE, or
#     CLOUDFLARE_API_TOKEN in the environment) is refused, so a box never
#     quietly holds both kinds;
#   - the file must exist, be readable and hold a run token: base64 of
#     Cloudflare's {"a": account, "t": tunnel id, "s": secret}. Anything else
#     (an API token pasted in by mistake, a cut-off paste) is refused;
#   - nothing is provisioned. The tunnel's ingress and DNS were set where it
#     was made (Prime, PLAT-146), and changes to them are made there, never
#     by putting an API token back on the box. TUNNEL_ALLOWED can't be
#     checked against the ingress without the API; that check belongs to
#     whoever made the tunnel. TUNNEL_NAME, TUNNEL_ALLOWED, DOMAIN,
#     CF_ACCOUNT_ID, CF_ZONE_ID, TUNNEL_CREATE and TUNNEL_TAKEOVER are unused;
#   - both connectors of an A/B pair use the same run token: one tunnel,
#     two connectors.
# Whitespace and line ends anywhere in the file are dropped (a run token
# holds none), so an editor's trailing newline or a wrapped paste still
# works.
if [ -n "${TUNNEL_RUN_TOKEN_FILE:-}" ]; then
  if [ -n "$CLOUDFLARE_API_TOKEN" ] || [ -n "${CLOUDFLARE_API_TOKEN_FILE:-}" ]; then
    if [ -n "${CLOUDFLARE_API_TOKEN_FILE:-}" ]; then both=CLOUDFLARE_API_TOKEN_FILE; else both="CLOUDFLARE_API_TOKEN (in the environment)"; fi
    CLOUDFLARE_API_TOKEN=
    refuse "choosing the tunnel's mode" "read the tunnel service's environment" \
      "one kind of token: TUNNEL_RUN_TOKEN_FILE (run-only) or CLOUDFLARE_API_TOKEN_FILE (provisioning)" \
      "both: TUNNEL_RUN_TOKEN_FILE and ${both}" \
      "a run-only box holds only its run token. Take CLOUDFLARE_API_TOKEN_FILE and the cloudflare_api_token secret out of the compose file (and CLOUDFLARE_API_TOKEN out of .env), delete secrets/cloudflare_api_token from the box, revoke that API token at Cloudflare if nothing else uses it, then run ./deploy/ship.sh --tunnel."
  fi
  run_problem=""
  if [ ! -e "$TUNNEL_RUN_TOKEN_FILE" ]; then
    run_problem="no file at ${TUNNEL_RUN_TOKEN_FILE}"
  elif ! RUN_TOKEN=$(cat "$TUNNEL_RUN_TOKEN_FILE" 2>/dev/null); then
    run_problem="${TUNNEL_RUN_TOKEN_FILE} exists but this container's user (uid $(id -u)) can't read it"
  else
    RUN_TOKEN=$(printf '%s' "$RUN_TOKEN" | tr -d ' \t\r\n')
    [ -n "$RUN_TOKEN" ] || run_problem="${TUNNEL_RUN_TOKEN_FILE} is empty"
  fi
  if [ -z "$run_problem" ]; then
    # base64 without its padding is common in a paste; put it back first.
    padded="$RUN_TOKEN"
    case $(( ${#padded} % 4 )) in 2) padded="${padded}==" ;; 3) padded="${padded}=" ;; esac
    RUN_TUNNEL=$(printf '%s' "$padded" | jq -Rr 'try (@base64d | fromjson
      | if (.a | type) == "string" and (.t | type) == "string" and (.s | type) == "string"
           and (.a | length) > 0 and (.t | test("^[0-9a-fA-F-]{8,64}$")) and (.s | length) > 0
        then .t else empty end) catch empty' 2>/dev/null)
    padded=
    [ -n "$RUN_TUNNEL" ] || run_problem="${TUNNEL_RUN_TOKEN_FILE} doesn't hold a tunnel run token (base64 of {\"a\", \"t\", \"s\"}); it may be an API token or a cut-off paste"
  fi
  if [ -n "$run_problem" ]; then
    RUN_TOKEN=
    refuse "reading the tunnel's run token" "read TUNNEL_RUN_TOKEN_FILE (${TUNNEL_RUN_TOKEN_FILE})" \
      "the tunnel's run token, in a file only this container's user can read" "$run_problem" \
      "write the run token to secrets/tunnel_run_token beside the compose file (Prime does this for a granted secret_files entry; by hand: authortools-tunnel README, \"Run-only mode\"), readable by uid 10001 and no one else, then run ./deploy/ship.sh --tunnel."
  fi
  echo "[cf] run-only: tunnel ${RUN_TUNNEL}, from its run token. No Cloudflare API calls: this box can't read or change the tunnel's ingress or DNS, and doesn't check TUNNEL_ALLOWED. Both are set where the tunnel was made (Prime, PLAT-146)."
  unused=""
  for v in CF_ACCOUNT_ID CF_ZONE_ID DOMAIN TUNNEL_NAME TUNNEL_ALLOWED TUNNEL_CREATE TUNNEL_TAKEOVER; do
    eval "val=\${$v:-}"
    [ -n "$val" ] && unused="$unused $v"
  done
  [ -n "$unused" ] && printf '%s\n' "[cf] run-only: not used here:${unused}"
  if [ "$DRY_RUN" = "1" ]; then
    RUN_TOKEN=
    echo "[cf] DRY RUN ok: would run tunnel ${RUN_TUNNEL} from its run token (run-only)"
    exit 0
  fi
  start_connector
fi

# PLAT-154 (Malorie, Dec 14: "assume that all variables and inputs could be
# malformed"): spaces and line ends are dropped from the account id, the zone
# id and the domain (a stray space or CR from .env), the ids are lowered, and
# the domain is lowered with any trailing dot cut, before anything reads them.
# A value that's only whitespace counts as unset.
CF_ACCOUNT_ID=$(printf '%s' "${CF_ACCOUNT_ID:-}" | tr -d ' \t\r\n' | tr 'A-F' 'a-f')
CF_ZONE_ID=$(printf '%s' "${CF_ZONE_ID:-}" | tr -d ' \t\r\n' | tr 'A-F' 'a-f')
DOMAIN=$(printf '%s' "${DOMAIN:-}" | tr -d ' \t\r\n' | tr 'A-Z' 'a-z')
DOMAIN="${DOMAIN%.}"

if [ -z "$CF_ACCOUNT_ID" ] || [ -z "$CF_ZONE_ID" ] || [ -z "$DOMAIN" ] \
   || { [ -z "$CLOUDFLARE_API_TOKEN" ] && [ -z "$api_token_problem" ] && [ -z "${CLOUDFLARE_API_TOKEN_FILE:-}" ]; }; then
  echo "[cf] Cloudflare API vars not fully set — no tunnel; idling"
  [ "$DRY_RUN" = "1" ] && { echo "[cf] DRY RUN ok: would idle"; exit 0; }
  unset CLOUDFLARE_API_TOKEN
  mkdir -p /run && touch /run/tunnel-idle
  exec tail -f /dev/null
fi

# With the account, zone and domain set, a missing token is a mistake, not a
# laptop: refuse (a dry run exits 3), so ship.sh --tunnel keeps the running
# connector rather than swapping in one that idles.
[ -n "$CLOUDFLARE_API_TOKEN" ] || refuse "reading the Cloudflare API token" \
  "read CLOUDFLARE_API_TOKEN_FILE (${CLOUDFLARE_API_TOKEN_FILE:-unset})" \
  "the API token, in a file only this container's user can read" "${api_token_problem:-nothing}" \
  "write the token to secrets/cloudflare_api_token beside the compose file (Prime does this for a granted secret_files entry; by hand: authortools-tunnel README, \"The token file\"), readable by uid 10001 and no one else, then run ./deploy/ship.sh --tunnel."

# Shapes (PLAT-154): Cloudflare's account and zone ids are 32 hex digits, and
# DOMAIN is a hostname. A malformed value is refused here, by name, rather than
# surfacing later as Cloudflare's bare "Authentication error".
is_cf_id() { printf '%s' "$1" | grep -Eq '^[0-9a-f]{32}$'; }
is_hostname() {
  [ "${#1}" -le 253 ] || return 1
  printf '%s' "$1" | grep -Eq '^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$'
}
# A refused value is never echoed whole: an API token pasted into the wrong
# line of .env would otherwise land in `docker logs` (Errata, PLAT-154). Got
# shows its first three characters and its length.
masked() {
  if [ "${#1}" -le 6 ]; then printf '%s characters (hidden)' "${#1}"
  else printf "'%s…', %s characters (the rest hidden in case it's a token)" "$(printf '%s' "$1" | cut -c1-3)" "${#1}"; fi
}
is_hostname "$DOMAIN" || refuse "checking DOMAIN" "read DOMAIN (TUNNEL_DOMAIN in .env)" \
  "a hostname, e.g. account.authortools.net" "$(masked "$DOMAIN")" \
  "fix TUNNEL_DOMAIN in .env, then run ./deploy/ship.sh --tunnel."
is_cf_id "$CF_ACCOUNT_ID" || refuse "checking CF_ACCOUNT_ID" "read CF_ACCOUNT_ID from .env" \
  "Cloudflare's account id: 32 hex digits" "$(masked "$CF_ACCOUNT_ID")" \
  "copy the Account ID from the Cloudflare dashboard (the account's home page, right-hand column) into CF_ACCOUNT_ID in .env, then run ./deploy/ship.sh --tunnel."
is_cf_id "$CF_ZONE_ID" || refuse "checking CF_ZONE_ID" "read CF_ZONE_ID from .env" \
  "Cloudflare's zone id: 32 hex digits" "$(masked "$CF_ZONE_ID")" \
  "copy the Zone ID from the Cloudflare dashboard (the zone's Overview page, right-hand column) for the zone ${DOMAIN} is in, into CF_ZONE_ID in .env, then run ./deploy/ship.sh --tunnel."

# The guard: DOMAIN must be one of the names this deployment may serve.
# Exact, case-insensitive match against the comma-separated list.
[ -n "$TUNNEL_NAME" ] || refuse "reading TUNNEL_NAME" "read TUNNEL_NAME from the tunnel service's environment" \
  "the tunnel's name, pinned in the compose file" "nothing (empty or unset)" \
  "put back TUNNEL_NAME under the tunnel service in the compose file (git diff shows the change), then run ./deploy/ship.sh --tunnel."
want=$(printf '%s' "$DOMAIN" | tr 'A-Z' 'a-z')
in_allowed "$want" || refuse "checking DOMAIN against TUNNEL_ALLOWED" "compare DOMAIN with TUNNEL_ALLOWED (exact, ignoring case)" \
  "one of '${TUNNEL_ALLOWED:-}'" "DOMAIN '${DOMAIN}'" \
  "fix DOMAIN in .env (TUNNEL_ALLOWED is pinned in the compose file so a typo in .env can't point the tunnel at another site), then run ./deploy/ship.sh --tunnel."
DOMAIN="$want"

# Provisioning retries with backoff until Cloudflare answers: a reboot during
# an API hiccup used to mean a box that served locally until someone noticed.
delay=5
while :; do
  provision_tunnel
  rc=$?
  [ "$rc" = 0 ] && break
  [ "$rc" = 2 ] && refuse "$REF_WHAT" "$REF_DID" "$REF_EXP" "$REF_GOT" "$REF_NEXT"
  if [ "$DRY_RUN" = "1" ]; then
    echo "[cf] DRY RUN: couldn't finish the checks (Cloudflare didn't answer as expected; the reason is above)"
    exit 4
  fi
  echo "[cf] provisioning failed; retrying in ${delay}s"
  sleep "$delay"
  delay=$((delay * 2))
  [ "$delay" -gt 300 ] && delay=300
done

start_connector
