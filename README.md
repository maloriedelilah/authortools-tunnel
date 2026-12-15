# authortools-tunnel

The fleet's one Cloudflare tunnel image (`standards:tunnel`, PLAT-107). Every
Linode site runs it as an **A/B pair**, by version and digest, and rolls it
with the shared **frontdoor.sh**. One build, one sum check, one entrypoint,
one place to fix. Before this, 14 repos each built their own.

| File | What it is |
|---|---|
| `Dockerfile` | Pinned alpine and cloudflared (both arch sums checked), runs as uid 10001 |
| `entrypoint.sh` | Provisions the tunnel, ingress and DNS from inside the container, with every guard checked before the first write, then runs cloudflared |
| `healthcheck.sh` | Healthy means cloudflared holds a connection to the edge |
| `compose.example.yml` | The A/B front door a site copies into its compose file |
| `frontdoor.sh` | Rolls Caddy and the tunnel one pair at a time; sites vendor it into `deploy/` |
| `readsecret.sh` | `read_secret` and `write_secret` for a deploy's one-line secret files; sites vendor it into `deploy/` |
| `test/` | The entrypoint against a mock Cloudflare API |

## What the image does

- **It provisions everything itself.** Given an API token it creates the
  named tunnel, pushes its ingress, makes `DOMAIN` its CNAME (an existing A
  record is turned over in place), then runs the connector. It's
  idempotent, and it retries with backoff until Cloudflare answers.
- **It checks the guards before writing anything:**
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
  - the run token goes to cloudflared as `--token-file`, a 0600 file on the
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
in `.env` today, with `write_secret` from the site's vendored
`deploy/readsecret.sh`. It asks for the value without showing it, and
refuses a pasted `NAME=` line, quotes, or nothing, before touching the file:

```sh
sudo install -d -m 0755 secrets
sudo bash -c '. deploy/readsecret.sh && write_secret secrets/cloudflare_api_token 10001 10001'
```

Compose (not swarm) bind-mounts the file as it is on the host. So it must
be readable by uid 10001, which owns it here, and by no one else. Then take
`CLOUDFLARE_API_TOKEN=` out of `.env`.

## Secret files: readsecret.sh

A deploy reads and writes one-line secret files: this token, a site key's
passphrase. `readsecret.sh` does both the same way on every site (Malorie,
Dec 14, after a token pasted as a whole `.env` line and an emptied file cost
an evening; General #7389, Errata's terms in #7395). Vendor it into
`deploy/` byte for byte, with its sha256 in `VENDORED.json`, and source it.

- `read_secret FILE VAR` puts FILE's value, cleaned, in the variable VAR.
- `write_secret FILE UID GID` takes the value from stdin (asked for, unechoed,
  on a terminal) and writes FILE at 0400, owned UID:GID.

Both accept what an editor or a paste leaves around a value: trailing
newlines or CRLFs, and spaces or tabs at either end. Both refuse, with
Did / Expected / Got / Next and a length at most:
- nothing, or only whitespace;
- a `NAME=` line (base64 `=` padding is fine);
- a value in quotes;
- whitespace inside it.

Neither prints the value, even under a caller's `set -x`. `write_secret`
refuses before it touches the old file, writes `FILE.new` owner-only from
the start, sets its owner, then renames it over FILE in the same folder.
`test/readsecret.sh` is its tests.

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
