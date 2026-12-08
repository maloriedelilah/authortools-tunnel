# frontdoor.sh — Caddy and the tunnel, for a site's deploy/ship.sh. The
# shared copy (standards:tunnel, PLAT-107): sites vendor it byte for byte into
# deploy/ (VENDORED.json, KS-100) beside the shared tunnel image. From Write's
# deploy/frontdoor.sh (WR-24, ported from account's AC-8; two pairs since
# WR-137), with the tunnel pulled by digest rather than built.
# Sourced, not run. Expects COMPOSE (an array: the docker compose command)
# and say() from ship.sh, and reads SHIPPED (what ship.sh has already put
# live) if it is set. Both functions return non-zero, with the reason on
# stderr as Did/Expected/Got/So far/Next (standards:errors), when the front
# door isn't what the repo says it should be.
#
# The front door is two pairs, each a Caddy and a connector of the one
# Cloudflare tunnel: caddy + tunnel, and caddy-b + tunnel-b (docker-
# compose.yml). Cloudflare spreads the tunnel's traffic over the connected
# connectors and stops sending to one that disconnects, and cloudflared
# drains its requests on SIGTERM. So a pair can be replaced while the other
# serves: stop its connector (it drains), recreate its Caddy, wait for it,
# start its connector, wait until it's connected; then the other pair. A
# pair is never taken down unless the other pair's connector is connected.

FRONT_PAIRS=("caddy tunnel" "caddy-b tunnel-b")
# What this deploy has changed in the front door so far, for a failure's
# "So far" (WR-137 r1 B3: never "nothing was changed" when something was).
FRONT_DONE=()
# The Caddies this run recreated: they serve the repo's Caddyfile already.
FRONT_ROLLED=()

# front_so_far: one line of what is live now, the deploy's and the front
# door's.
front_so_far() {
  local all=("${SHIPPED[@]+"${SHIPPED[@]}"}" "${FRONT_DONE[@]+"${FRONT_DONE[@]}"}")
  if [ "${#all[@]}" -eq 0 ]; then
    echo "nothing was changed"
  else
    local line="" x
    for x in "${all[@]}"; do line="${line:+$line; }$x"; done
    echo "$line"
  fi
}

# front_fail DID EXPECTED GOT NEXT: a failure, in the standard's shape.
front_fail() {
  {
    echo "ship: Did: $1"
    echo "  Expected: $2"
    echo "  Got: $3"
    echo "  So far: $(front_so_far)"
    echo "  Next: $4"
  } >&2
}

# front_state SERVICE: its container's state — running, created (made but
# never started), exited, restarting… — or missing.
front_state() {
  local cid
  cid="$("${COMPOSE[@]}" ps -aq "$1" 2>/dev/null || true)"
  [ -n "$cid" ] || { echo missing; return; }
  docker inspect -f '{{.State.Status}}' "$cid" 2>/dev/null || echo missing
}

# front_running SERVICE: whether its container is running (a connector a
# failed roll left stopped isn't).
front_running() {
  [ "$(front_state "$1")" = running ]
}

# Seconds to wait for a Caddy to be healthy, and for a connector to connect.
FRONT_CADDY_WAIT="${FRONT_CADDY_WAIT:-60}"
FRONT_TUNNEL_WAIT="${FRONT_TUNNEL_WAIT:-180}"

# front_health SERVICE: healthy | unhealthy | starting | running (no
# healthcheck yet: a container made before WR-137) for a running one;
# otherwise its state (created, exited…) or missing. A container that
# isn't running is never read from its last check (r2 B2).
front_health() {
  local state cid
  state="$(front_state "$1")"
  [ "$state" = running ] || { echo "$state"; return; }
  cid="$("${COMPOSE[@]}" ps -aq "$1" 2>/dev/null || true)"
  docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}running{{end}}' "$cid" 2>/dev/null || echo missing
}

# front_wait SERVICE SECONDS: until healthy (or running, with no
# healthcheck). A connector that refuses (its log says REFUSED) fails at
# once. Returns non-zero with the reason on stderr.
front_wait() {
  local svc="$1" secs="$2" state line
  printf 'waiting for %s' "$svc"
  for _ in $(seq 1 $(( (secs + 1) / 2 ))); do
    state="$(front_health "$svc")"
    case "$state" in
      healthy|running) echo " ok"; return 0 ;;
    esac
    case "$svc" in
      tunnel*)
        line="$("${COMPOSE[@]}" logs --no-log-prefix "$svc" 2>/dev/null | grep -m1 'REFUSED' || true)"
        if [ -n "$line" ]; then
          echo
          echo "$line" >&2
          front_fail "start the new ${svc} container" "it connects to Cloudflare" "it refused (above)" \
            "read ${COMPOSE[*]} logs --tail=40 ${svc}, fix what it names, and ship again"
          return 1
        fi ;;
    esac
    printf '.'; sleep 2
  done
  echo
  front_fail "wait ${secs} seconds for ${svc} to be healthy" "healthy" "${state}" \
    "read ${COMPOSE[*]} logs --tail=40 ${svc}, fix what it names, and ship again"
  return 1
}

# front_other_up TUNNEL: the other pair, its Caddy healthy and its
# connector connected, must be serving before this pair comes down, or the
# site would have no way in (r1 L1: a connected connector in front of a
# dead Caddy is no way in either).
front_other_up() {
  local mine="$1" pair other_caddy other_tunnel svc state
  for pair in "${FRONT_PAIRS[@]}"; do
    other_caddy="${pair% *}"; other_tunnel="${pair#* }"
    [ "$other_tunnel" = "$mine" ] && continue
    for svc in "$other_caddy" "$other_tunnel"; do
      state="$(front_health "$svc")"
      [ "$state" = healthy ] && continue
      # A pair just created by ship.sh's "the whole stack exists" step may
      # still be starting: give it its time before refusing, and say so.
      echo "${svc} is ${state}; waiting for it before ${mine}'s pair comes down"
      front_wait "$svc" "$FRONT_TUNNEL_WAIT" >/dev/null 2>&1 && continue
      state="$(front_health "$svc")"
      front_fail "take ${mine}'s pair down, with the other pair serving" "${svc} healthy" "${svc} ${state}, so the site would have no way in; ${mine}'s pair was left as it was" \
        "read ${COMPOSE[*]} logs --tail=40 ${svc}, get it healthy, and ship again"
      return 1
    done
  done
}

# front_stack_up: ship.sh's "the whole stack exists" step. Everything not
# running yet is created and started (--no-recreate leaves what exists
# alone). A connector that is missing, or was made and never started (a
# first `up` that gave up waiting for its Caddy, r2 B2), is started here,
# once its Caddy is healthy (depends_on). One that was running and is now
# stopped stays out: a roll that didn't finish left it in front of a Caddy
# that wasn't healthy, and starting it would put that pair back in
# Cloudflare's rotation for the rest of the deploy (r1 B4); caddy_sync
# starts it once its Caddy checks out.
front_stack_up() {
  local stack pair caddy t state
  mapfile -t stack < <("${COMPOSE[@]}" config --services | grep -vx -e tunnel -e tunnel-b)
  if ! "${COMPOSE[@]}" up -d --no-recreate "${stack[@]}"; then
    front_fail "create and start what isn't running yet (all but the connectors)" "all of it up" "compose failed (above)" \
      "read the error, fix it, and ship again"
    return 1
  fi
  for pair in "${FRONT_PAIRS[@]}"; do
    caddy="${pair% *}"; t="${pair#* }"
    state="$(front_state "$t")"
    case "$state" in
      running) ;;
      missing|created)
        echo "${t} is ${state}; starting it once ${caddy} is healthy"
        if ! "${COMPOSE[@]}" up -d --no-recreate "$t"; then
          front_fail "start ${t} (${state}) behind ${caddy}" "${caddy} healthy, then ${t} running" "compose gave up (above); ${caddy} is $(front_health "$caddy")" \
            "read ${COMPOSE[*]} logs --tail=40 ${caddy} (and the backend's, which its health goes through); once it's healthy, ship again"
          return 1
        fi
        FRONT_DONE+=("${t} started (it was ${state})") ;;
      *)
        echo "${t} is ${state} (a roll that didn't finish, or stopped by hand); it stays out until ${caddy} checks out below" ;;
    esac
  done
}

# front_sha SERVICE: the sha256 of the Caddyfile that Caddy sees.
front_sha() {
  "${COMPOSE[@]}" exec -T "$1" sha256sum /etc/caddy/Caddyfile 2>/dev/null | cut -d' ' -f1 || true
}

# front_roll_caddy CADDY TUNNEL WANT: replace one pair's Caddy with its
# connector out of the way.
front_roll_caddy() {
  local caddy="$1" tunnel="$2" want="$3" have
  front_other_up "$tunnel" || return 1
  say "Front door: ${caddy} (its connector ${tunnel} drains first; the other pair serves)"
  # Each step checked here: this runs under `|| return 1`, where set -e is
  # off (r2 L3).
  if ! "${COMPOSE[@]}" stop -t 40 "$tunnel"; then
    front_fail "stop ${tunnel} so ${caddy} can be replaced" "it stops, draining its requests" "compose failed (above)" \
      "read the error and ship again"
    return 1
  fi
  FRONT_DONE+=("${tunnel} stopped")
  if ! "${COMPOSE[@]}" up -d --no-deps --force-recreate "$caddy"; then
    front_fail "recreate ${caddy}" "a new ${caddy} container" "compose failed (above); ${tunnel} is stopped and the other pair is serving" \
      "read the error; the next ship rolls this pair first"
    return 1
  fi
  FRONT_DONE+=("${caddy} recreated")
  FRONT_ROLLED+=("$caddy")
  for _ in $(seq 1 30); do
    have="$(front_sha "$caddy")"
    [ "$have" = "$want" ] && break
    sleep 1
  done
  if [ "$have" != "$want" ]; then
    front_fail "recreate ${caddy} with the repo's Caddyfile" "its Caddyfile's sha256 ${want:0:12}" "${have:-no answer}; ${tunnel} is stopped and the other pair is serving" \
      "read ${COMPOSE[*]} logs --tail=40 ${caddy}; check the caddy/Caddyfile mount, then ship again"
    return 1
  fi
  front_wait "$caddy" "$FRONT_CADDY_WAIT" || return 1
  if ! "${COMPOSE[@]}" up -d --no-deps "$tunnel"; then
    front_fail "start ${tunnel} again behind the new ${caddy}" "it running" "compose failed (above); ${caddy} is healthy and the other pair is serving" \
      "read the error; the next ship rolls this pair first"
    return 1
  fi
  FRONT_DONE+=("${tunnel} started again")
  front_wait "$tunnel" "$FRONT_TUNNEL_WAIT" || return 1
  FRONT_DONE+=("${tunnel} connected")
  echo "${caddy}: recreated, serving the repo's Caddyfile (${want:0:12}); ${tunnel} connected"
}

# caddy_sync [recreate]
# Make both Caddies serve the repo's caddy/Caddyfile, and prove it.
#   - Compare the Caddyfile's sha256 on the host and inside each Caddy. A
#     Caddy that sees a different file (a stale mount) is recreated, its
#     pair at a time.
#   - A pair whose connector is stopped (a roll that failed last time) is
#     rolled too, so its connector starts only once its Caddy is healthy
#     (r1 B4).
#   - Otherwise check the file on both, then reload each. A file either
#     Caddy rejects stops the deploy before either is reloaded, so the two
#     never serve different files (r1 B2); Caddy keeps the old config
#     running, so the site stays up while you fix the file.
#   - With "recreate", recreate both, a pair at a time (a new Caddy image).
caddy_sync() {
  local want pair caddy tunnel have out reload=() reloaded=()
  want="$(sha256sum caddy/Caddyfile | cut -d' ' -f1)"
  for pair in "${FRONT_PAIRS[@]}"; do
    caddy="${pair% *}"; tunnel="${pair#* }"
    have="$(front_sha "$caddy")"
    if [ "${1:-}" = recreate ] || [ "$have" != "$want" ] || ! front_running "$tunnel"; then
      if [ "${1:-}" != recreate ] && [ "$have" != "$want" ]; then
        echo "${caddy} sees a different Caddyfile from the repo's (${have:-none} vs ${want}); recreating it"
      elif [ "${1:-}" != recreate ]; then
        echo "${tunnel} is stopped (a roll that didn't finish); rolling its pair, so it starts only behind a healthy ${caddy}"
      fi
      front_roll_caddy "$caddy" "$tunnel" "$want" || return 1
      continue
    fi
    reload+=("$caddy")
  done
  local rolled="${FRONT_ROLLED[*]:-}"
  for caddy in "${reload[@]+"${reload[@]}"}"; do
    if ! out="$("${COMPOSE[@]}" exec -T "$caddy" caddy validate --config /etc/caddy/Caddyfile 2>&1)"; then
      printf '%s\n' "${out:-(no output)}" | grep -v '^$' | tail -5 >&2 || true
      front_fail "check caddy/Caddyfile in ${caddy} before reloading" "a valid Caddyfile" \
        "${caddy} rejected it (above), so no Caddy was reloaded with it; serving the repo's file: ${rolled:-none}, the rest still the previous one" \
        "fix caddy/Caddyfile and ship again"
      return 1
    fi
  done
  for caddy in "${reload[@]+"${reload[@]}"}"; do
    if ! out="$("${COMPOSE[@]}" exec -T "$caddy" caddy reload --config /etc/caddy/Caddyfile 2>&1)"; then
      printf '%s\n' "${out:-(no output)}" | grep -v '^$' | tail -5 >&2 || true
      local serving="${reloaded[*]:-} ${rolled}" next="fix what Caddy names and ship again; both Caddies still serve the previous file"
      serving="$(echo "$serving" | xargs)"
      [ -n "$serving" ] && next="fix what Caddy names and ship again; until then the Caddies serve different files"
      front_fail "reload ${caddy} with caddy/Caddyfile (it passed caddy validate)" "the reload taken" \
        "${caddy} refused it (above) and still serves the previous file; serving the new one: ${serving:-none}" "$next"
      return 1
    fi
    reloaded+=("$caddy")
    FRONT_DONE+=("${caddy} reloaded with the new Caddyfile")
    echo "${caddy}: reloaded, serving the repo's Caddyfile (${want:0:12})"
  done
}

# tunnel_ship
# Build the new tunnel image and preflight it (DRY_RUN=1: every check,
# nothing written) before replacing a running connector. A refusal stops
# here, with the reason, and both connectors keep serving. Then replace
# the connectors one at a time, each only while the other is connected,
# failing at once if a new container refuses after all. A tunnel-only site
# has no other way in, so this is the difference between a typo in .env
# being a message and being an outage.
tunnel_ship() {
  local out rc pair tunnel
  # The image is the shared one, named by version and digest in the compose
  # file (standards:tunnel): pull it, never build a tunnel here.
  if ! "${COMPOSE[@]}" pull tunnel tunnel-b; then
    front_fail "pull the tunnel image named in the compose file" "it pulls" "the pull failed (above); the running connectors are untouched" \
      "check the image line (version@sha256 from the authortools-tunnel release notes) and that the box can reach ghcr.io, then ship again with --tunnel"
    return 1
  fi
  say "Tunnel preflight (the new image's checks; nothing is changed)"
  if out="$("${COMPOSE[@]}" run --rm --no-deps -T -e DRY_RUN=1 tunnel 2>&1)"; then rc=0; else rc=$?; fi
  printf '%s\n' "$out" | grep '\[cf\]' || printf '%s\n' "$out" | tail -5
  case "$rc" in
    0) ;;
    3) front_fail "preflight the new tunnel image (DRY_RUN=1)" "its checks pass" "it would refuse (reason above); the running connectors are untouched" \
         "fix what it names (usually .env) and ship again with --tunnel"
       return 1 ;;
    *) front_fail "preflight the new tunnel image (DRY_RUN=1)" "exit 0" "exit ${rc}, before it finished; the running connectors are untouched" \
         "read the output above, then ship again with --tunnel"
       return 1 ;;
  esac
  for pair in "${FRONT_PAIRS[@]}"; do
    tunnel="${pair#* }"
    front_other_up "$tunnel" || return 1
    say "Front door: ${tunnel} (it drains; the other connector serves)"
    if ! "${COMPOSE[@]}" up -d --no-deps --force-recreate "$tunnel"; then
      front_fail "recreate ${tunnel} from the new image" "a new ${tunnel} container" "compose failed (above); the other connector is serving" \
        "read ${COMPOSE[*]} logs --tail=40 ${tunnel}, fix it, and ship again with --tunnel"
      return 1
    fi
    FRONT_DONE+=("${tunnel} recreated from the new image")
    front_wait "$tunnel" "$FRONT_TUNNEL_WAIT" || return 1
    FRONT_DONE+=("${tunnel} connected")
  done
}
