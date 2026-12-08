#!/bin/sh
# Healthy means cloudflared holds at least one connection to the edge:
# /ready on its metrics port answers 200 then, 503 with none. An idle
# container (no Cloudflare values) has nothing to be unhealthy about.
# On failure it says Did / Expected / Got / Next / So far (AC-59); Docker
# keeps the output, so `docker inspect --format '{{json .State.Health}}'
# <container>` shows it.
[ -f /run/tunnel-idle ] && exit 0
code=$(curl -s --max-time 4 -o /dev/null -w '%{http_code}' "http://127.0.0.1:2000/ready" 2>/dev/null)
rc=$?
[ "$rc" = 0 ] && [ "$code" = 200 ] && exit 0
if [ "$rc" != 0 ]; then
  got="no answer (curl exit ${rc}): cloudflared isn't listening, either still starting or stopped by a REFUSED"
else
  got="HTTP ${code} (503 means no connection to the edge yet)"
fi
printf 'tunnel health check failed.\n    Did:      GET http://127.0.0.1:2000/ready (cloudflared'"'"'s metrics port)\n    Expected: 200, at least one connection to the edge\n    Got:      %s\n    Next:     read the tunnel logs (docker compose -f <the compose file> logs --tail=80 tunnel). A REFUSED block there names the setting to fix; otherwise cloudflared is still connecting and retries on its own.\n    So far:   nothing changed (this check only reads)\n' "$got"
exit 1
