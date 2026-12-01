# mTLS for raw socket traffic: Go, HAProxy, Vault

New here? Read [HOW-IT-WORKS.md](HOW-IT-WORKS.md) first.

**Test setup only.** Vault runs in dev mode: in memory, unsealed, a root token, plain HTTP. Do not use it in production.

## Run

Needs Docker with Compose v2, `make`, `openssl`.

```bash
make test
```

This removes any previous stack, builds, starts, runs every case and prints a PASS/FAIL table.
It takes about one certificate TTL plus a minute. Output is also saved to `test-output.log`.
The stack stays up afterwards. Only one run at a time (`.test.lock`).

```bash
make up
```

```bash
make logs
```

```bash
make down
```

`make` generates a random dev root token into `.env` (git-ignored). The Vault dev server prints that token in its own log.

## Change the TTL

```bash
CERT_TTL=2m make test
```

`CERT_TTL` (default `5m`) accepts one unit: `90s`, `5m`, `1h`. The Vault roles cap it at `max_ttl=1h` ([vault/init.sh](vault/init.sh)).
`make test` has only been run with `5m`. `1m` was tried by hand for 2.5 minutes. Shorter values were not tried.

- Vault Agent re-issues at about half the TTL (`lease_renewal_threshold = 0.5` in each `agent.hcl`).
- The client reconnects after half of its certificate's remaining life ([go/client/main.go](go/client/main.go)).
- The watcher notices a new PEM within about 3 s.

## Flow

```
              +----------------------- vault (dev mode) ------------------------+
              | pki (root CA) -> pki_int (intermediate CA)                      |
              | roles: mtls-server (CN server), mtls-client (CN client)         |
              | AppRole: client, server; each policy allows one issue path      |
              +------^--------------------------------------------------^-------+
                     | AppRole login, issue                             |
 client (uid vagent) |                          server                  |
 +-------------------+------+      +------------------------------------+------------+
 | Vault Agent              |      | Vault Agent (uid vagent)                        |
 |   -> /etc/mtls/client.pem|      |   -> /etc/mtls/{server,ca-chain}.pem            |
 |                          |      | watcher (uid haproxy): haproxy -c, then USR2    |
 | Go client                | mTLS | HAProxy mode tcp :9443 (uid haproxy)            |
 |   one long connection ---+------+-> verify required, CN must be "client"          |
 |                          |      |   | unix socket + PROXY v2 (caller CN)          |
 |                          |      |   v                                             |
 |                          |      | Go echo server (uid sockserver)                 |
 |                          |      |   /run/app/echo.sock, SO_PEERCRED = haproxy     |
 +--------------------------+      +-------------------------------------------------+

 vault-init (one script, idempotent): configures Vault, writes role_id and secret_id (0400)
 into one tmpfs volume per host, then idles so the tmpfs stays mounted.
```

## Files

| Path | What |
|---|---|
| `docker-compose.yml` | The four containers and their hardening |
| `vault/init.sh` | PKI, roles, policies, AppRole, secret delivery |
| `server/` | HAProxy config, agent config, watcher, entrypoint, Dockerfile |
| `client/` | Agent config, entrypoint, Dockerfile |
| `go/server`, `go/client` | Echo server and client (standard library only) |
| `test.sh` | All test cases |

## Design notes

**Three users in one non-root container.** The `server` container starts as the unprivileged user `launcher`. It starts each
service through `switch-user`, a copy of `setpriv` with file capabilities `cap_setuid,cap_setgid`, executable only
by the `launcher` group. The services end up with no capabilities and are not in that group.
The cost: it needs `cap_add: [SETUID, SETGID]` and cannot set `no-new-privileges`.
In production, run the three as separate systemd units with `User=` and none of this is needed.

**Who can read what on `server`.** The private key is readable by `vagent` and group `haproxy` only. The AppRole
credentials are readable by `vagent` only. `/run/app` and `/etc/mtls` are setgid (`2750`), so the socket (`0660`)
and PEM files get group `haproxy` without the Go server being in that group.

**Reload.** `haproxy -W` plus `SIGUSR2`. The old worker keeps its connections until they close. There is no
`hard-stop-after`, so a client that never disconnects keeps an old worker alive indefinitely.

## Limits to know before reusing this

- TLS checks certificates only at the handshake. An open connection continues after either certificate expires.
  Short TTLs limit new sessions, not existing ones.
- No revocation (no CRL or OCSP). A stolen certificate works until it expires.
- The CN allowlist is only as strong as the CA. HAProxy accepts a `CN=client` client certificate signed under
  the root, by any issuer or role. Here only the `mtls-client` role and the root token can create one.
- Restarting the `vault` container wipes the dev server. Run `make down` then `make up`.
- `secret_id` never expires and is reusable. Production should use short-lived, wrapped, delivered secret IDs.
- Vault traffic is plain HTTP, so private keys cross the Compose network unencrypted.
- The echo server limits a line to 64 KiB and has no connection limit.
