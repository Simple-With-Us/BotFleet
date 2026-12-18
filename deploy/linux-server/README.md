# BotFleet On A Linux Server

The BF-2600 [storage and resource scaffold](../../docs/rollouts/2026-10-30-linux-storage-scaffold.md) adds mount/device guards, volume-backed temporary paths and explicit resource/log-rotation inputs.  It is not installed by a code-only update.  Its private namespace keeps the volume busy until the service stops; live isolation and placement evidence remain unasserted.

This directory deploys the BotFleet harness headless on a Linux host (the Hetzner box) as the `jay` user.  Every file the harness writes lives under one root on the `/mnt/fleet-extra` volume.  The only way in is a Tailscale serve URL that carries an owner credential.

## What Runs Where

| Piece | Where | Notes |
|---|---|---|
| Harness | `127.0.0.1:8799` | `node --experimental-strip-types server/index.ts`, plus the webhook listener on `8800`. |
| Owner gate | `127.0.0.1:8798` | `deploy/linux-server/owner-gate.mjs`, a reverse proxy in front of the harness. |
| Tailnet URL | `https://<host>.<tailnet>.ts.net:8799` | `tailscale serve` in front of the gate. |
| Units | `botfleet-server.service`, `botfleet-owner-gate.service` | System units, both run as `@BF_USER@` with `UMask=0007`. |

The runtime root (`BF_ROOT`) holds everything the service writes:

```
/mnt/fleet-extra/apps/botfleet-server/     BF_ROOT
├── home/      the service user's HOME: engine logins, caches, credentials
├── data/      OMB_DATA_DIR: harness state, workspaces, checkpoints
├── logs/      server.log and historical owner-gate.log (new gate logs use journal)
├── bin/       installed startup/preflight helpers retained through code rollback
├── tmp/       TMPDIR
├── config/    server.env, infisical-read-token and harness-infisical-token
├── workdir/   the systemd working directory
└── node/      the private Node install (v24)

/mnt/fleet-extra/Code/BotFleet-server/     BF_CODE, the detached checkout
```

## The Security Model

The harness binds loopback and treats every loopback caller as the owner.  That is why nothing may forward an unauthenticated remote caller to it, and why the gate exists.

- The gate accepts a request only when the caller is on loopback, the request carries an owner credential, the browser `Origin` (when present) equals the single allowed public origin, and `sec-fetch-site` is not `cross-site`.
- The gate rewrites `Host` to `127.0.0.1:8799` and strips the identity, forwarding, `sec-fetch-*` and Cloudflare edge headers, so the harness sees a plain loopback caller and nothing else.
- `tailscale serve` is tailnet only.  Never enable Funnel: Funnel is public and adds no identity header, which would leave the gate with no owner check at all.
- No port is exposed to the public internet, and nothing listens on a routable address.
- The unit templates configure ordinary root paths read-only and put application data and literal temporary paths on the volume.  `/run`, `/dev/shm` and live namespace behavior still need recipe 12's write attempts; configuration text alone proves no isolation.  Private volume propagation keeps the volume busy until both services stop.
- The companion bridge is one more hop behind the same gate: when Infisical names the bridge's advertised origin, the gate answers five paths under `/api/companion/bridge/` by passing them to the bridge on loopback, with the owner credential and nothing else about the caller.
- Any local process on the host can still reach `127.0.0.1:8799` directly, the same as on the Mac today.  Only trusted users should have shell access on the host, and every bot shell runs as the service user.

## Where The Configuration Lives

Infisical is the sole source of truth for every secret, setting and on/off switch, so the owner gate reads its whole configuration from the vault and reads no environment variable at all.  There is no fallback chain and no local copy: if the vault cannot be read, the gate says so and exits, and systemd restarts it.

The gate reads the **BotFleet** project (`836aebe2-c8f7-4e09-978e-7e3e82500bce`), environment **`prod`**, path **`/botfleet-server`**, once at start:

| Infisical name | Kind | What the gate does with it |
|---|---|---|
| `BOTFLEET_SERVER_GATE_TOKEN` | secret | The desktop gate token.  The gate hashes it in memory and keeps only the sha256, so a leaked configuration cannot be replayed as a credential. |
| `BOTFLEET_OWNER_LOGINS` | config | Comma-separated Tailscale logins on the owner allowlist. |
| `BOTFLEET_PUBLIC_ORIGIN` | config | The only browser `Origin` the gate accepts. |
| `BOTFLEET_COMPANION_BRIDGE_ORIGIN` | config | Optional. When it is set, this host has a companion bridge and the gate answers the `/api/companion/bridge/` prefix for the desktop app. The gate keeps only that fact; the bridge reads the origin itself. |

At least one of `BOTFLEET_OWNER_LOGINS` and `BOTFLEET_SERVER_GATE_TOKEN` has to be there: without an owner credential the gate refuses to start rather than wave every request through to the harness.

### The One Local Item: config/infisical-read-token

Reading the vault needs a key, so the gate keeps one local file:

```
/mnt/fleet-extra/apps/botfleet-server/config/infisical-read-token
```

- A **read-only Infisical service token** (`st.…`), scoped to the BotFleet project, the `prod` environment and the `/botfleet-server` path.  It grants reading those secrets and nothing else.
- Mode `0600`, owned by the service user (`jay`), a regular file: the gate refuses a symlink, a wrong mode or a foreign owner.
- The installer refuses to run without it.  Create it with:

```sh
sudo install -m 600 -o jay -g fleet /dev/null /mnt/fleet-extra/apps/botfleet-server/config/infisical-read-token && sudo -u jay bash -c 'IFS= read -rs t && printf %s "$t" > '/mnt/fleet-extra/apps/botfleet-server'/config/infisical-read-token'
```

The token is read from the terminal without echo and written straight into the file, so it never reaches argv or the shell history.

### The harness vault token file

A second local file, distinct from the gate's token above: the key the harness itself reads its vault secrets with.  It lives beside the gate's file, as `config/harness-infisical-token`.

```
/mnt/fleet-extra/apps/botfleet-server/config/harness-infisical-token
```

- A **read-only Infisical service token** (`st.…`), scoped to the BotFleet project, the `prod` environment and the folders the harness reads: the root path, plus `/zulip` when Zulip credentials come from the vault (`zulip.credentialSource: "infisical"`).  It grants reading those secrets and nothing else.
- Mode `0600`, owned by the service user (`jay`), a regular file: `start.sh` refuses a symlink, a non-regular file, a foreign owner, or any group/other permission bits, prints one line naming the file and the reason, and starts the server without it.
- `start.sh` loads it into `INFISICAL_TOKEN` only when the environment does not already set one; an `INFISICAL_TOKEN` already in the environment always wins.  The project itself comes from `INFISICAL_PROJECT_ID` in `config/server.env` (or the stored Settings); the token file carries only the token.
- The file is optional and the installer never creates it: without it (and without `INFISICAL_TOKEN` in the environment) the harness simply has no vault to read.  Create it with:

```sh
sudo install -m 600 -o jay -g fleet /dev/null /mnt/fleet-extra/apps/botfleet-server/config/harness-infisical-token && sudo -u jay bash -c 'IFS= read -rs t && printf %s "$t" > '/mnt/fleet-extra/apps/botfleet-server'/config/harness-infisical-token'
```

The token is read from the terminal without echo and written straight into the file, so it never reaches argv or the shell history.

### The Two Owner Credentials

The gate has two doors, and which one you use depends on the device you connect from.

| Credential | Header | For |
|---|---|---|
| Tailscale login | `Tailscale-User-Login` | A user-owned device, such as a phone.  `tailscale serve` adds the header, and the gate compares it with `BOTFLEET_OWNER_LOGINS`. |
| Desktop gate token | `x-botfleet-gate-token` | A tagged device, such as a `tag:prod` Mac.  `tailscale serve` adds no identity header for a tagged device, so the desktop app presents the shared token instead. |

Either one opens the gate.  Both still have to pass the Origin and `sec-fetch-site` checks, and both still have to come in over the loopback connection from `tailscale serve`.

### Rotating The Token

1. Change `BOTFLEET_SERVER_GATE_TOKEN` in Infisical (BotFleet, prod, `/botfleet-server`).
2. Restart the gate: `sudo systemctl restart botfleet-owner-gate`.  The configuration is read once at start, so this is the step that makes the new value live.
3. Reload it on the Mac: **BotFleet menu > Server > Reload From Infisical**, and let the app restart into the new token.

Rotating the token does not touch `BOTFLEET_OWNER_LOGINS`, so a phone signed in as the owner keeps working while the desktop app is updated.

### The Tailscale ACL

The Mac has to be allowed to reach the server's HTTPS port (`8799`) in the tailnet ACL.  A tagged device is a device in the tailnet like any other, and it still has to be granted access: without an ACL rule that allows the `tag:prod` Mac to reach the server on port `8799`, the connection is dropped before it ever reaches `tailscale serve` and the gate never sees it.

## Still Outside Infisical

- `config/server.env`: the harness launch parameters (`OMB_*`).  These still live on the host and are tracked as a follow-up to move them into Infisical.
- The engine CLIs' own login files under the service user's home.  Those belong to the CLIs, not to BotFleet.

### V8 Heap Size

`config/server.env` may set `BF_NODE_HEAP_MB` (default `6144`).  `start.sh` passes it to the harness as `--max-old-space-size`, so the V8 heap stays fixed instead of being derived from the unit's cgroup `memory.high`, which `fleet-coding-memory` lowers dynamically: a 1.3 GB ceiling once yielded a 256 MB heap and a boot-time "Reached heap limit" crash in `node:sqlite`.  The value has to be an integer from 512 to 65536; anything else fails the unit at start with exit 2.  It is a command-line flag rather than `NODE_OPTIONS` because Datadog's APM injector appends `--require` to `NODE_OPTIONS`.

## Install, Update, Uninstall

```sh
# Preview every action first.
sudo deploy/linux-server/install.sh --dry-run

# Install.  The Infisical read token has to exist first; the installer says
# exactly how to create it when it does not.
sudo deploy/linux-server/install.sh

# Update to origin/main and restart both units.
sudo deploy/linux-server/update.sh

# Remove the units and the tailnet URL.  The data and the checkout are kept.
sudo deploy/linux-server/uninstall.sh
```

Every value is overridable from the environment: `BF_USER`, `BF_GROUP`, `BF_ROOT`, `BF_CODE`, `BF_REPO`, `BF_REF`, `NODE_VERSION`, `TS_HTTPS_PORT`, `HARNESS_READY_TIMEOUT_SECONDS`.  The owner gate's own port is fixed at `8798` in code, because the gate is a loopback listener in front of a loopback harness and there is nothing about it to configure.  The installer refuses any root that is not under `/mnt/fleet-extra`, verifies the Node tarball against the published `SHASUMS256.txt`, refuses a dirty checkout, and installs Node 24.18.0 into `BF_ROOT/node`.

The installer and updater wait up to 180 seconds for a healthy harness.  Set `HARNESS_READY_TIMEOUT_SECONDS` from 1 to 3600 seconds in the invocation.  Pass the assignment to `sudo` so the elevated script receives the override.

```sh
sudo HARNESS_READY_TIMEOUT_SECONDS=240 deploy/linux-server/update.sh
```

An install from before the move to Infisical still has `config/gate.env` and `config/desktop-token` on disk.  The gate does not read them any more.  Once `BOTFLEET_SERVER_GATE_TOKEN`, `BOTFLEET_OWNER_LOGINS` and `BOTFLEET_PUBLIC_ORIGIN` are in Infisical, delete both files by hand; the installer prints that note and never deletes them for you.

## Which Revision Is Live

`/api/health` carries `sourceCommit` and `sourceDirty`: the git identity the running process pinned at startup (server/runtime-identity.ts).  A checkout moved afterwards cannot relabel it, so the health answer names the revision the process is actually running, not the revision the disk currently holds.  `sourceDirty: true` means the tree the process booted from carried uncommitted changes, so the commit alone does not describe the running code.

`verify-live-revision.mjs` is the deterministic check.  It reads the health answer and compares it with the commit a deploy was supposed to land:

```sh
node deploy/linux-server/verify-live-revision.mjs --expect <commit>
node deploy/linux-server/verify-live-revision.mjs --expect-ancestor <commit>
```

It prints exactly one verdict — `VERDICT PASS`, `VERDICT NOT DEPLOYED`, or `VERDICT BLOCKED` when the readback cannot answer (unreachable, malformed, or carrying no usable revision) — and exits 0, 1, or 2 to match.  Ancestor mode passes when the live revision is the named commit or a descendant of it, judged by `git merge-base` in the checkout the script runs in (override with `--checkout`).  update.sh runs the exact check as its last step, against the checkout it just deployed.

## Signing Engines In On The Server

Each engine CLI is signed in on the server itself, as the service user, with the server home.  Do not copy login files from the Mac.

```sh
sudo -u jay env HOME=/mnt/fleet-extra/apps/botfleet-server/home claude login
sudo -u jay env HOME=/mnt/fleet-extra/apps/botfleet-server/home codex login --device-auth
sudo -u jay env HOME=/mnt/fleet-extra/apps/botfleet-server/home <other-cli> login
```

The logins land under `BF_ROOT/home`, so they survive a restart and are visible to the harness, which runs with the same `HOME`.

## Connecting The Desktop App

The Mac app reads its server target from Infisical, from the **BotFleet** project, environment **`prod`**, path **`/botfleet-server`**:

| Infisical name | What the app does with it |
|---|---|
| `BOTFLEET_SERVER_MODE` | `local` or `remote`: which server this launch talks to. |
| `BOTFLEET_SERVER_URL` | The server, when the mode is `remote`: the tailnet URL of the gate, `https://<host>.<tailnet>.ts.net:8799`. |
| `BOTFLEET_SERVER_GATE_TOKEN` | The `x-botfleet-gate-token` the app presents to the gate: the same value the gate hashes. |

Set `BOTFLEET_SERVER_MODE` to `remote`, fill in the other two, then pick **BotFleet menu > Server > Reload From Infisical**.  The app reads the vault again and offers to restart into the new server.

There is no local copy and no environment variable to set: Infisical is the only source, so a value that is not in the vault is not a value the app has.

### The One Local Item: the Keychain token

Reading the vault needs a key, so the Mac keeps exactly one local item: a **read-only Infisical service token** (`st.…`), scoped to the BotFleet project, the `prod` environment and the `/botfleet-server` path.  It lives in the login Keychain as a generic password.  Add it with:

```sh
security add-generic-password -U -s "BotFleet Infisical read token" -a botfleet -w
```

The command prompts for the value, so the token never reaches argv or the shell history.  Without that item the app has no Infisical bootstrap at all: it runs against the server on this Mac, and the Server menu says "No Infisical Token In The Keychain".

The old `server-target.json` in the app's user-data directory is no longer read.  When it is still there the app says so once at launch and keeps going; delete it.

The app reaches the gate, the gate checks the credential the app presented, and the request continues to the harness on loopback.  The token is never written to a log and never leaves this Mac.

## The Companion Bridge (Default-Off)

The bridge is a restricted companion route for a phone that must reach the server while the Mac is asleep.  It sits beside the owner gate, listens on loopback only, and answers the same owner credential the gate does: a Tailscale login on the allowlist, or the desktop gate token.  The routes it serves are the ones the phone uses, and the harness routes it forwards cross byte for byte, so a cursor parameter never changes shape on the way through.

It is default-off in two layers, and neither is optional:

- The installer writes and enables the unit only when the host asks for it:  `BF_COMPANION_BRIDGE=1`.  Without that, `install.sh`, `update.sh` and `uninstall.sh` behave exactly as they do without it, and no bridge unit, route or file exists.
- The process itself refuses to start without an owner credential, so an installed but unconfigured unit fails loudly instead of serving an open route.

### Mac Approval Relay

The relay is off by default.  It lets a native Mac send an approval to an iPhone that is already paired with both that Mac and this Linux bridge.  Only Linux needs the APNs signing key.  Each host keeps its own phone pairing and the Mac continues to own the pending request.

1. On the Mac, save and test the HTTPS Linux host.  Its authenticated bridge advertisement must match the phone’s saved HTTPS bridge address.  Setup stops if two saved hosts match.
2. With both computers reachable, open **Settings → Connection & Security → Mac Approval Relay** on the paired phone and choose **Turn On**.  The phone registers its notification tokens on each host and checks that both hosts report the same link before showing **On**.
3. If either computer was unavailable, choose **Check Again** or **Retry Setup**.  Choose **Turn Off** before forgetting a pairing.  Removing a saved connection on the phone alone cannot revoke a remote registration.

Linux can deliver the request while the phone app is in the background.  The Mac must still be reachable to answer it.  A supported Lock Screen choice checks the original pending card on the Mac and waits for a receipt.  An alert for a question opens the conversation.  If Apple definitively rejects a Live Activity start token, the bridge can send a regular alert to that same phone.  An uncertain send is never retried as an alert.

### Installing It

```sh
sudo BF_COMPANION_BRIDGE=1 deploy/linux-server/install.sh
```

### Publishing Its Tailnet Route

The installer prints the command and does not run it.  Publishing a route is a deliberate act, so it stays a deliberate act:

```sh
tailscale serve --bg --https=8800 http://127.0.0.1:8797
```

Tailscale Serve stays inside the tailnet.  Never enable Funnel:  Funnel is public and adds no identity header, which would leave the bridge without an owner check at all.  The bridge takes its own https port, so publishing it never disturbs the harness's route.

### The Contract With The Phone

The bridge speaks the shipped iOS app's own contract, so no new phone build is needed to pair with it:

- Before pairing, the app probes `GET /api/health` and then redeems a code or QR token at `POST /api/pair`; both sit behind the owner credential, and neither asks for a device credential.
- `POST /api/pair` runs the same window logic as `POST /api/companion/pairing/redeem`: one spend, an attempt budget and a replay for the same request id, answering `201` with the body the app decodes as `PairResponse`.
- After pairing, the app syncs through the harness routes the Mac companion sidecar allows a paired phone (`companion/src/routes.ts`), which `companion-bridge.mjs` copies pattern for pattern.
- Five sidecar rows are not forwarded: the three companion routes the bridge answers itself, `POST /api/bots/:id/computer/join`, which needs a per-device grant the bridge does not have, and the two update actions `POST /api/update/check` and `POST /api/update/run`, whose purpose is to stop and replace the harness.
- On the phone's behalf the bridge does what the sidecar does: it checks the two `PATCH` bodies that reach broader harness routes against the sidecar's field lists, and withholds `resumeCursors` and `sshAlias` from JSON and event-stream responses.
- The advertisement (`GET /api/companion/endpoints`, and `endpoints` in the pairing answer) carries the bridge's own route: `BOTFLEET_COMPANION_BRIDGE_ORIGIN` from Infisical when it is set, else the route the request arrived on, read from the forwarding headers a proxy in front of the bridge sets.
- Both answers say `isBridge: true`. A computer never sends it. A phone that reads it knows the pairing belongs beside its Mac pairing rather than in its place, which is what lets it follow the server when the Mac says it runs `serverFirst`, and fall back to the Mac when the server does not answer (BF-2714).

`BOTFLEET_COMPANION_BRIDGE_ORIGIN` is optional config in the same Infisical folder as the gate's names (BotFleet, prod, `/botfleet-server`):

- One absolute `http` or `https` origin, or a comma-separated list with the preferred one first, with no path, credentials, query or fragment.
- A value that is present and unusable stops the bridge at start, naming the Infisical name and the rule it broke and never the value.
- The owner gate reads the same name for one fact, whether this host has a bridge at all, and never for the value.

### Setting A Phone Up From The Mac App

The Mac app's gate credential is bound to the one origin it enrolled on, so the app never talks to the bridge's own route.   When `BOTFLEET_COMPANION_BRIDGE_ORIGIN` is set, the owner gate answers five paths on the server's origin by passing them to the bridge on loopback, and the Mac app's Settings → Phone tab shows the server's code, QR, phones and routes beside the Mac's own (`ServerBridgePairingBackend`).

- The five paths sit under `/api/companion/bridge/`: `GET endpoints`, `POST pairing/open`, `POST pairing/close`, `GET devices` and `DELETE devices/<id>`.
- The owner credential crosses this hop on purpose, and nothing else about the caller does: the bridge makes the same owner decision again on its own listener.
- Any other path under that prefix is refused at the gate with `404`, so the bridge's other owner-only routes are never reached through it.
- On a server where the origin is not set the gate does not answer the prefix, and the Mac app reports that the server has no phone pairing.
- A bridge that is not answering is a `502` from the gate, and the harness is reached as before.
- `POST pairing/close` forgets the bridge's open window whole, code and QR credential alike; a close the bridge's durable state cannot hold is answered `503` and the window stays open.

### What It Holds

The bridge owns its own pairing window, its own device registry and its own advertisement; no secret is shared with the Mac.  The registry holds digests only: a redeemed credential is shown to the phone once and kept as its sha256, compared with a timing-safe comparison, and a malformed entry is skipped rather than trusted.  A revoked device keeps its row, so a replayed pairing cannot mint a fresh credential for it.

### Its Own State


The bridge keeps its device registry and its pairing window in one state file, under the fleet volume, written owner-only and replaced atomically.  A paired phone that forgets its pairing after a restart is a phone the owner has to pair again, and a revocation a restart forgets is a revocation that does not exist.  The file holds digests only: the device credential itself is never written down, so a copied state file cannot be replayed as a credential.  A state file that is a symlink, that anyone but the owner can read, or that has a second name is refused rather than read.

### The APNs Sender

The bridge reads its APNs key material through the scoped read-only Infisical path (`APNS_KEY_P8` and `APNS_KEY_ID`, or `AUTHKEY_<KEY_ID>` for a pinned key) and through nothing else.  The key id and the team id come from the vault as well, never from source:  a governed identifier pinned in code goes stale and reads as one nobody reviewed.  With no key id or no team id in the vault, the sender is off and the startup line says which name is missing.  It does not read the environment for a key, and it does not create a key or a grant: the sender is off until the owner has put key material in the vault.  The startup line says which of those it is, and never prints a value.

### Verifying It, In Isolation

The recipe below runs the bridge against a fake harness on loopback.  It touches no live service, no phone and no vault:

```sh
export PATH=/mnt/fleet-extra/apps/scratch/bin:$PATH TMPDIR=/tmp
node --test deploy/linux-server/companion-bridge-server.node-test.mjs
```

That covers the owner credential, the default-deny route table, the pairing window and its spend and replay, the digest-only registry, the byte-for-byte proxying and the APNs locus.  The real-phone end-to-end run is BF-2652, and it needs a physical iPhone and an owner-authorized route; neither is done by the bridge.

`node --test deploy/linux-server/companion-bridge.node-test.mjs` holds the forwarded list to the sidecar's, pattern for pattern, and names every sidecar row the bridge does not forward.

### What The Bridge Does Not Do

- It does not retire the Node `:8810` companion sidecar.  That stays until a real-phone end-to-end run passes.
- It does not send push notifications.  It resolves the key material; the sender itself is the harness's, and one device never has two senders.
- It does not change any harness route, and it does not answer a route the phone does not use.

## Health Checks

```sh
curl -fsS http://127.0.0.1:8799/api/health
curl -fsS -H "Tailscale-User-Login: you@example.com" http://127.0.0.1:8798/__gate/health
# $BOTFLEET_SERVER_GATE_TOKEN holds the value from Infisical.
curl -fsS -H "x-botfleet-gate-token: $BOTFLEET_SERVER_GATE_TOKEN" http://127.0.0.1:8798/__gate/health
systemctl status botfleet-server botfleet-owner-gate
tail -f /mnt/fleet-extra/apps/botfleet-server/logs/server.log
journalctl -u botfleet-owner-gate.service -f
journalctl -u botfleet-server.service -n 100
```

The harness health route is loopback only.  The gate health route answers without touching the harness, but it still requires an owner credential.

New gate logs and startup preflight errors use the service journal; historical `owner-gate.log` files are kept.  Journald is host-managed and may consume root-disk space; no per-app journal quota or disk budget is established by this scaffold.

## Limits

- No Mac desktop control, no USB phone bridge, no Electron voice helpers and no Personal Voice on the server.  Those stay on the Mac.
- This targets the current Node harness; the Node harness decommission plan is BF-2515, so follow that plan when it lands.
- One owner per server.  Multi-user accounts are out of scope for now.
- The engines run as the service user on the host, so a bot can reach anything that user can reach.
- The gate is the only supported front door.  Pointing anything else at `127.0.0.1:8799` from off-host would turn every caller into the owner.
