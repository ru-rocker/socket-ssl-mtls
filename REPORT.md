# Test report, 2026-12-01

**Result: 13 of 13 cases PASS** in a clean run started 16:03 UTC with `CERT_TTL=5m`
(`COMPOSE_PROJECT_NAME=mtls-verify make test`), after the hosts and identities were renamed to `client`, `server`
and `client-x`. Full output: `test-output.log` (git-ignored, overwritten by each run).
The design works for raw TCP traffic in this simulation.

## Results

| # | Case | Result | Evidence seen |
|---|---|---|---|
| 1 | Happy path | PASS | `echo from server [cn=client]: msg 1` |
| 2 | No client certificate | PASS | client: `tls: certificate required`; HAProxy: `peer did not return a certificate` |
| 3 | Valid certificate, CN `client-x` | PASS | HAProxy: `state=PR cn="client-x" verify=0`; the Go server never saw it |
| 4 | Different CA, CN `client` | PASS | client: `tls: unknown certificate authority` |
| 5 | Expired certificate | PASS | accepted before expiry; after it, `tls: expired certificate` |
| 6 | Rotation | PASS | served serial `48236B20…` → `43443F7D…` (16:06:27) → `21C8D1A4…` (16:09:11); no restarts |
| 7 | Long connection across reloads | PASS | one connection, 166 messages, 2 reloads, 88 replies after the first |
| 8 | Unix socket protection | PASS | `nobody`: `Permission denied`; uid 10099: `rejected … (SO_PEERCRED)`; uid 99 passes that check |
| 9 | PROXY v2 caller CN | PASS | server: `accepted peer uid=99 … caller_cn="client"` |
| S1 | Init script idempotent | PASS | re-run kept both CAs and both hosts' credentials |
| S2 | AppRole isolation | PASS | other role: HTTP 403; wrong name on own role: refused |
| S3 | Hardening | PASS | no uid 0, no effective capabilities, read-only rootfs, cap_drop ALL, no Docker socket |
| S4 | Client rotates before expiry | PASS | reconnected on a newer certificate, no errors |

In case 3 the TLS handshake succeeds and HAProxy then closes the connection. That is how a `tcp-request content`
allowlist behaves.

Checked by hand after that run, not part of `test.sh`:

- The old HAProxy worker exited once the connection it held was closed.
- Killing the echo server restarted `server` (`restarts=1`) and a new connection worked. All connections drop when this happens.
- Using the server certificate as a client certificate was refused: `tls: unsupported certificate`.

## Versions

HAProxy 3.4.9 (OpenSSL 3.5.9) · Vault 2.2.2, server and agents · Go 1.27.4 · Docker Engine 29.5.2 ·
Compose v5.1.4 · Docker Desktop on macOS, linux/arm64. `haproxy -vv` and `vault version` are in the test output.

## Problems found and what changed

No HAProxy or Vault Agent option failed.

| Problem | Change |
|---|---|
| `error loading configuration from /etc/vault-agent/agent.hcl: stat …: permission denied` | `COPY --chmod=0644` also set that mode on the new directory. The directory is now created first. |
| `Cannot open configuration file/directory /etc/haproxy/haproxy.cfg : Permission denied` | Same cause, same fix. |
| First full run: S2 failed (12 of 13) | Test bug: it read server's credentials as `launcher`, which is correctly denied. It now uses `vagent`. |
| Two later runs failed or were invalid | `make test`, `make up` and `make down` ran against the same stack during the test. Added a lock against two test runs; ran the final one under its own project name. The lock does not stop `make up` or `make down`. |

## Where this differs from the request

- `/run/app` and `/etc/mtls` are `2750`, not `0750`. The setgid bit gives the socket and PEM files group `haproxy`
  without putting the Go server in that group, which would let it read the private key.
- `server` adds `SETUID` and `SETGID` and has no `no-new-privileges`, to run three non-root users in one container.
- The Go server requires the PROXY v2 header; case 9 is not a switch.

## Not verified

- `make test` with any TTL other than 5m (`1m` was only tried by hand for 2.5 minutes).
- Running longer than about 7 minutes. The agent's token has a 1h maximum; re-login after that was not observed.
- Refusal of TLS 1.1 or older, and a TLS 1.2 session.
- The watcher keeping the old configuration when `haproxy -c` fails.
- Behaviour during a Vault outage.
- A Linux server or amd64. File capabilities and tmpfs ownership options were tried on Docker Desktop only.

## Risks for a real deployment

- An open connection outlives its certificate. In case 7 the probe's client certificate expired at 16:08:45 and the
  connection was still echoing at 16:09:17. Short TTLs only limit new sessions.
- No revocation, no `hard-stop-after`, non-expiring `secret_id`, plain HTTP to a dev-mode Vault that prints its
  root token in its log.
- Group `haproxy` can both open the socket and read the server key. Use two groups if anything else needs the socket.
- More in the README under "Limits".
