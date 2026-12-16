# authortools-tunnel

The fleet's one Cloudflare tunnel image (`standards:tunnel`, PLAT-107). Every
Linode site runs it as an **A/B pair**, by version and digest, and rolls it
with the shared **frontdoor.sh**. One build, one sum check, one entrypoint,
one place to fix. Before this, 14 repos each built their own.

| File | What it is |
|---|---|
| `Dockerfile` | Pinned alpine and cloudflared (both arch sums checked), runs as uid 10001 |
| `entrypoint.sh` | Run-only: runs the connector from the tunnel's run token alone. Provisioning: makes the tunnel, ingress and DNS from inside the container, with every guard checked before the first write, then runs cloudflared |
| `healthcheck.sh` | Healthy means cloudflared holds a connection to the edge |
| `compose.run-only.example.yml` | The A/B front door in run-only mode, the target for every site |
| `compose.example.yml` | The A/B front door in provisioning mode (an API token on the box) |
| `frontdoor.sh` | Rolls Caddy and the tunnel one pair at a time; sites vendor it into `deploy/` |
| `test/` | The entrypoint against a mock Cloudflare API |

## What the image does

It runs in one of two modes, and a box sets one or the other, never both:

- **Run-only** (`TUNNEL_RUN_TOKEN_FILE`, PLAT-151): the box holds only its
  tunnel's run token. That's the target for every site (`standards:tunnel`,
  PLAT-146 C). See [Run-only mode](#run-only-mode).
- **Provisioning** (`CLOUDFLARE_API_TOKEN_FILE`): the box holds a Cloudflare
  API token and makes its own tunnel, ingress and DNS. Everything below
  this list describes this mode.

- **It provisions everything itself.** Given an API token it creates the
  named tunnel, pushes its ingress, makes `DOMAIN` its CNAME (an existing A
  record is turned over in place), then runs the connector. It's
  idempotent, and it retries with backoff until Cloudflare answers.
- **It checks the guards before writing anything:**
  - `CF_ACCOUNT_ID` and `CF_ZONE_ID` must be 32 hex digits, and `DOMAIN` a
    hostname. Spaces and line ends are dropped first, and case doesn't
    matter (PLAT-154);
  - `CF_ZONE_ID` must be the zone `DOMAIN` is in. Its name is read first, so
    another zone's id, or a token that can't read the zone, is refused by
    name instead of failing later as Cloudflare's bare "Authentication
    error";
  - `DOMAIN` must be in `TUNNEL_ALLOWED`;
  - `TUNNEL_NAME` must be set;
  - an existing tunnel serving another site's host is refused;
  - a CNAME pointing elsewhere is refused unless `TUNNEL_TAKEOVER=1`.

  A refusal is final and says Did / Expected / Got / Next.
- **`DRY_RUN=1`** runs every check and exits before the first write:
  - 0: it would provision;
  - 3: it would refuse;
  - 4: it couldn't check.

  `frontdoor.sh` runs this before replacing a connector.
- **It's hardened (KS-31):**
  - the API token comes from a file (`CLOUDFLARE_API_TOKEN_FILE`), never the
    environment, so `docker inspect` and `compose config` never show it;
  - the run token goes to cloudflared as `--token-file`, a 0400 file on the
    container's tmpfs;
  - it runs as uid 10001, read-only, with every capability dropped.
- **A/B:** the B connector sets `TUNNEL_CREATE=0`, so on a fresh box it
  waits for A to create the tunnel instead of racing it (Write's WR-144). On
  SIGTERM, cloudflared drains for 30 s.

## Using it in a site

1. **Compose:** copy the services from `compose.example.yml` (`tunnel`,
   `tunnel-b`, the `cloudflare_api_token` secret, the two front networks)
   and add `caddy-b` beside your Caddy. Change only what's marked CHANGE:
   - the image line, version@digest, from the latest release;
   - `TUNNEL_NAME`;
   - `TUNNEL_ALLOWED`;
   - `CADDY_SVC`.

   Delete the site's own `tunnel/` folder. Never `build:` a tunnel.
2. **platform.json:**
   - name the tunnel services with `"image"` (version@digest) and
     `"version_check": "cloudflared"`, with no `build`;
   - list the token under `secret_files`:
     `{"name": "cloudflare_api_token", "services": ["tunnel", "tunnel-b"]}`;
   - take `CLOUDFLARE_API_TOKEN` out of `secrets`.
3. **deploy/:** vendor `frontdoor.sh` byte for byte. List it in the site's
   `VENDORED.json` with its sha256 from the release, and call `tunnel_ship`
   from `ship.sh --tunnel`.
4. **CI:** check that the compose tunnel services are hardened and take
   the token as a secret, as this repo's `compose` job does.

### The token file

Prime writes `secrets/cloudflare_api_token` beside the compose file for a
granted `secret_files` entry. To write it by hand, use the same token that's
in `.env` today:

```sh
umask 077; mkdir -p secrets
IFS= read -rs TOKEN && printf '%s\n' "$TOKEN" > secrets/cloudflare_api_token && unset TOKEN
sudo chown 10001:10001 secrets/cloudflare_api_token && sudo chmod 0400 secrets/cloudflare_api_token
```

Compose (not swarm) bind-mounts the file as it is on the host. So it must
be readable by uid 10001, which owns it here, and by no one else. Then take
`CLOUDFLARE_API_TOKEN=` out of `.env`.

## Run-only mode

The box holds the tunnel's **run token** and nothing else from Cloudflare.
A run token can run its one tunnel and do nothing more: it can't read or
change ingress, DNS or any other tunnel. So a leaked run token lets someone
answer for that one tunnel until it's rotated, where a leaked API token can
rewrite the whole zone.

**What the connector does:**
- reads the token from `TUNNEL_RUN_TOKEN_FILE` and checks that it's a run
  token (base64 of Cloudflare's `{"a", "t", "s"}`). An API token pasted in
  by mistake, a cut-off paste, an empty or unreadable file, or a box that
  also has `CLOUDFLARE_API_TOKEN_FILE` (or `CLOUDFLARE_API_TOKEN`) is
  refused with Did / Expected / Got / Next;
- drops spaces and line ends from the file, so an editor's newline or a
  wrapped paste still works;
- makes **no** Cloudflare API call, and logs the tunnel id it's running;
- hands cloudflared a 0400 copy on the tmpfs as `--token-file`.

`DRY_RUN=1` exits 0 with the tunnel id, or 3 with the reason. `frontdoor.sh`
uses it the same way as in provisioning mode. Both connectors of the A/B
pair use the same token (one tunnel, two connectors), so `TUNNEL_CREATE`
doesn't apply.

### Where ingress and DNS are changed now

**Centrally, never from the box.** In this mode the connector can't see or
change which hosts the tunnel serves, or their DNS, and it doesn't check
`TUNNEL_ALLOWED`. That check belongs to whoever makes the tunnel.
- **Once Prime makes tunnels (PLAT-146),** a change to a site's hosts is a
  change to the site's settings there.
- **Until then,** the account owner makes it in the Cloudflare dashboard:
  Zero Trust → Networks → Tunnels → the tunnel → Public Hostnames. The CNAME
  for a new host is added in the same place.

Never put an API token back on a box to add or change a host. A run-only
box with an API token as well is refused.

### Moving a site to run-only

The tunnel stays the same: same id, same ingress, same DNS. Only what the box
holds changes.
1. **Get the run token.** In the Cloudflare dashboard, open Zero Trust →
   Networks → Tunnels → the site's tunnel → Configure, and copy the token
   from the install command (the long string after `--token` or
   `service install`).
2. **Write it to the box,** beside the compose file:
   ```sh
   umask 077; mkdir -p secrets
   IFS= read -rs TOKEN && printf '%s\n' "$TOKEN" > secrets/tunnel_run_token && unset TOKEN
   sudo chown 10001:10001 secrets/tunnel_run_token && sudo chmod 0400 secrets/tunnel_run_token
   ```
3. **Compose:** change the tunnel services to match
   `compose.run-only.example.yml`. Use the `tunnel_run_token` secret and
   `TUNNEL_RUN_TOKEN_FILE`, and take out the `cloudflare_api_token` secret,
   `CLOUDFLARE_API_TOKEN_FILE`, `CF_ACCOUNT_ID`, `CF_ZONE_ID`, `DOMAIN`,
   `TUNNEL_NAME`, `TUNNEL_ALLOWED`, `TUNNEL_CREATE` and `TUNNEL_TAKEOVER`.
4. **platform.json:** list `{"name": "tunnel_run_token", "services":
   ["tunnel", "tunnel-b"]}` under `secret_files` in place of
   `cloudflare_api_token`.
5. **CI:** check the tunnel services the way this repo's `compose` job checks
   the run-only example. The environment is exactly
   `TUNNEL_RUN_TOKEN_FILE`, and `tunnel_run_token` is the only secret.
6. **Ship** with `./deploy/ship.sh --tunnel`. The dry run names the tunnel,
   and the pairs roll one at a time.
7. **Then take the API token off the box:**
   - delete `secrets/cloudflare_api_token` and any `CLOUDFLARE_API_TOKEN`
     or `CF_*` lines in `.env`;
   - revoke that API token in Cloudflare (My Profile → API Tokens), unless
     another box still uses it.

## Releasing

1. Change what you need. For a new cloudflared, change the version and both
   sums together, from that release's notes, and re-hash the downloaded
   binaries. It needs a PR, green CI and Errata's review, as anywhere.
2. An admin tags the merge commit on main `v<cloudflared version>-<n>`,
   for example `v2026.12.0-1`. `n` counts this repo's own releases on that
   cloudflared. A tag ruleset limits `v*` tags to admins, and the workflow
   refuses a tag that isn't exactly that shape or isn't on main.
3. The `release` workflow then:
   - checks that the tag matches the Dockerfile;
   - builds amd64 and arm64 natively and pushes them;
   - joins them as `ghcr.io/maloriedelilah/tunnel:<version>`;
   - prints the digest to pin in the run summary.
4. Bump each site's image line, one line per site, and ship with `--tunnel`.

The image holds no secrets, and the package is public, so the boxes pull
it without signing in.
