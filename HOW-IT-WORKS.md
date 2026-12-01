# How to understand this project

Read top to bottom. Stop whenever you know enough: sections 1-3 give the idea, 4-6 the mechanics, 7-10 are for
working on it. How to run it is in [README.md](README.md), test results in [REPORT.md](REPORT.md).

## 1. The idea

Two programs talk over a raw TCP connection. Think of a building:

- Both sides show an **ID card** (a certificate). This two-way check is the "m" (mutual) in mTLS.
- An **ID office** (Vault) prints the cards. They are valid for about 5 minutes.
- An **assistant** on each side (Vault Agent) fetches a new card before the old one expires.
- A **doorman** (HAProxy) checks the caller's card, then checks the name on it against a guest list with one name:
  `client`.
- The **person inside** (Go server) has no street door. It only takes visitors the doorman brings in.

```
Go client  == mTLS over TCP, port 9443 ==>  HAProxy  ---- Unix socket ---->  echo server
(client)                                     (server)                         (server)
```

## 2. The moving parts

`client` and `server` in `code style` are the two containers (the two hosts). `client` is also the allowed
certificate name and the Go client's program name.

| Container | Process (user) | Its one job | File |
|---|---|---|---|
| `vault` | Vault server | Signs certificates | [docker-compose.yml](docker-compose.yml:10) |
| `vault-init` | shell script | Sets up Vault, hands each host its password | [vault/init.sh](vault/init.sh) |
| `client` | Vault Agent (`vagent`) | Keeps `client.pem` fresh | [client/agent.hcl](client/agent.hcl) |
| `client` | Go client (`vagent`) | Sends a line every 5 s | [go/client/main.go](go/client/main.go) |
| `server` | Vault Agent (`vagent`) | Keeps `server.pem` fresh | [server/agent.hcl](server/agent.hcl) |
| `server` | watcher (`haproxy`) | Reloads HAProxy when the PEM changes | [server/watcher.sh](server/watcher.sh) |
| `server` | HAProxy (`haproxy`) | TLS and the allowlist | [server/haproxy.cfg](server/haproxy.cfg) |
| `server` | Go server (`sockserver`) | Echoes lines | [go/server/main.go](go/server/main.go) |

The processes on one host never call each other, except across the socket. They cooperate through **files**:
the agent writes a PEM, the watcher notices it, the client reads it on its next connection.

## 3. Words you need

| Word | Meaning here |
|---|---|
| Certificate | A public key plus a name, signed by a CA. Useless without the matching private key. |
| PEM | Text file format. `server.pem` holds private key, certificate and CA chain together. |
| CA, root, intermediate | The signer. The root signs the intermediate; the intermediate signs everything else. |
| CN | The name in the certificate: `server`, `client`. |
| EKU / key usage | What a certificate is for. A server certificate cannot be used as a client certificate. |
| TTL | How long a certificate lives. |
| Vault PKI role | A rule for what may be issued: which name, which usage, how long. |
| AppRole | A machine login: `role_id` (like a user name) plus `secret_id` (like a password). |
| Policy | What a logged-in token may do. Here: issue from exactly one PKI role. |
| `mode tcp` | HAProxy forwards bytes. It knows nothing about HTTP or your protocol. |
| Unix socket | A local connection point that is a file, so file permissions apply to it. |
| `SO_PEERCRED` | Linux tells the server which user is on the other end of a Unix socket. It cannot be faked by the caller. |
| PROXY protocol v2 | A small binary header HAProxy puts before your data, carrying the caller's address and CN. |
| Master-worker reload | HAProxy starts a new worker with new files; the old worker finishes its connections. |

## 4. Story one: startup

1. `vault` starts empty, in dev mode.
2. `vault-init` builds the CAs, two PKI roles, two policies and two AppRoles
   ([init.sh](vault/init.sh:7)), writes `role_id` and `secret_id` into one in-memory volume per host, and stays
   running.
3. On each host the agent logs in with those two files and asks for a certificate.
4. The agent writes the PEM files.
5. In the `server` container the watcher, which was waiting for the files ([watcher.sh](server/watcher.sh:9)), starts HAProxy.
   The Go server creates its socket.
6. In the `client` container the entrypoint, also waiting, starts the Go client. It may log a few connection errors and retry.

## 5. Story two: one message

| Step | What happens | The check | If it fails |
|---|---|---|---|
| 1 | Client opens TCP to `server:9443` | none | `connection refused` |
| 2 | HAProxy shows `server.pem` | Client: signed by my CA, and named `server`? | client refuses |
| 3 | Client shows `client.pem` | HAProxy: signed by my CA, not expired, client usage? ([cfg](server/haproxy.cfg:17)) | handshake fails |
| 4 | HAProxy reads the CN | Is it `client`? ([cfg](server/haproxy.cfg:20)) | connection closed |
| 5 | HAProxy opens the Unix socket | Kernel: may this user open the file? | `Permission denied` |
| 6 | Server accepts | Is the peer the `haproxy` user? ([main.go](go/server/main.go:73)) | closed |
| 7 | Server reads the PROXY header | Verified certificate with a CN? ([proxyproto.go](go/server/proxyproto.go)) | closed |
| 8 | `msg 1` goes in, the echo comes back | none: the connection is already trusted | |

Steps 1-7 happen **once per connection**. After that, only step 8 repeats.

## 6. Story three: certificates being replaced

This is the confusing part, because several timers run independently.

| Timer | Value (with `CERT_TTL=5m`) | Where |
|---|---|---|
| Certificate life | 5 min. `openssl` shows 5 min 30 s because Vault backdates the start by 30 s. | PKI role |
| Agent fetches a new one | about half way | `lease_renewal_threshold` |
| Watcher notices it | within about 3 s | [watcher.sh](server/watcher.sh:16) |
| Client reconnects | half of the *remaining* life of the certificate it connected with | [main.go](go/client/main.go:61) |
| Agent's own Vault login | token 20 min, at most 1 h | [init.sh](vault/init.sh:38) |
| HAProxy idle timeout | 1 h | [haproxy.cfg](server/haproxy.cfg:8) |

A real run (times UTC, from the final test):

```
14:44:14  client connects with certificate A (expires 14:49:13). A test probe connects too and never reconnects.
14:46:44  client reconnects. The agent on that host has not renewed yet, so this is certificate A again.
14:46:53  server reloads HAProxy with its new server certificate.
14:47:59  client reconnects and now picks up certificate B (expires 14:51:48).
14:49:13  certificate A expires. The probe's open connection does not care.
14:49:33  server reloads again.
14:49:45  the probe is still being echoed on its first connection.
```

Two lessons:

1. **A reload does not cut connections.** The old HAProxy worker stays until its connections close.
2. **An expiry does not cut connections either.** Certificates are checked only when a connection is opened.

## 7. What stops what

| Someone tries to... | Stopped by | Test |
|---|---|---|
| connect with no certificate | `verify required` | 2 |
| use a certificate from another CA | `ca-file` | 4 |
| use an expired certificate | TLS verification | 5 |
| use a valid certificate with another name | CN allowlist | 3 |
| open the socket as a random local user | directory and socket permissions | 8 |
| open the socket as a user who passes the permissions | `SO_PEERCRED` | 8 |
| use `client`'s Vault login to make a server certificate | Vault policy | S2 |
| make Vault issue `client-x` through a host's own role | PKI role `allowed_domains` | S2 |

Not stopped: a stolen `client.pem` works until it expires (and a connection opened with it stays open), anyone
holding the Vault root token can issue anything, and `root` on a host can read its keys.

## 8. Why the odd parts exist

| You see | Because |
|---|---|
| `vault-init` ends with a very long `sleep` | The secret volumes are in memory. If no container holds them, they are emptied. |
| `switch-user` in `server` | One container needs three users without running anything as root. It is `setpriv` with just enough privilege to change user ([Dockerfile](server/Dockerfile:17)). On real servers, systemd `User=` replaces it. |
| Directories are `2750` | The leading `2` makes new files belong to group `haproxy`. So the Go server can create the socket for HAProxy without being allowed to read the private key. |
| Two agent templates make the same `secret` call | The agent runs that call once, so both files come from one certificate. |
| `umask` in the Go server | The socket is born with mode `0660`, with no moment where it is more open. |
| `GetClientCertificate` in the client | Otherwise Go silently sends no certificate if the CA does not match, and test 4 would test the wrong thing. |
| Service-x connects, then gets `EOF` | The allowlist runs after the handshake. The certificate is genuine; the name is not welcome. |
| No `hard-stop-after` | It would cut long connections after a reload. |

## 9. Touch it

Start the stack:

```bash
make up
```

Send one message:

```bash
docker compose exec client client -once
```

See your own ID card:

```bash
docker compose exec client openssl x509 -in /etc/mtls/client.pem -noout -subject -issuer -dates -ext extendedKeyUsage
```

See the card HAProxy shows. Run it again a few minutes later and the serial differs:

```bash
docker compose exec client sh -c 'openssl s_client -connect server:9443 -servername server -cert /etc/mtls/client.pem -key /etc/mtls/client.pem -CAfile /etc/mtls/ca-chain.pem </dev/null 2>/dev/null | openssl x509 -noout -subject -serial -enddate'
```

Be refused for having no card (expect `certificate required`):

```bash
docker compose exec client client -once -cert ''
```

See which user runs each process:

```bash
docker compose top server
```

See who owns the keys and the socket:

```bash
docker compose exec -u haproxy server ls -l /etc/mtls /run/app
```

Try the socket as a stranger (expect `Permission denied`):

```bash
docker compose exec -u nobody server socat - UNIX-CONNECT:/run/app/echo.sock
```

Pass the file permissions but fail the user check (expect `Connection reset by peer`, and
`rejected peer uid=10099` in the log):

```bash
docker compose exec -u 10099:haproxy server sh -c 'echo hi | socat -t2 - UNIX-CONNECT:/run/app/echo.sock'
```

Read what `client` is allowed to do in Vault:

```bash
docker compose exec vault-init vault policy read client
```

Ask Vault for a name the role does not allow (expect a refusal):

```bash
docker compose exec vault-init vault write pki_int/issue/mtls-client common_name=client-x
```

Follow both hosts' logs (Ctrl-C to stop):

```bash
make logs
```

Reading the HAProxy lines: `state=--` is a normal session, `state=PR` means the proxy refused it,
`handshake-failed` comes with the TLS reason in `ssl_err`.

### Experiment 1: remove your own access

1. In [haproxy.cfg](server/haproxy.cfg:20), change `client` to `someone-else`.
2. Run `make up` (the file is built into the image).
3. Send one message. Expect `ERROR EOF`, and `state=PR cn="client"` in `docker compose logs server`.
4. Put the name back and run `make up` again.

### Experiment 2: watch rotation quickly

```bash
CERT_TTL=1m make up
```

```bash
make logs
```

A new `[watcher] ... reloaded` line appears about every 30 seconds, and the client reconnects about as often.

Finish with:

```bash
make down
```

## 10. When it breaks

| Symptom | Look at |
|---|---|
| `tls: certificate required` | The client sent no certificate. Check `-cert`. |
| `ERROR EOF` right after `connected` | Usually the allowlist (`state=PR`). Also check the server log for `rejected`. |
| `tls: unknown certificate authority` | Certificate and `ca-file` come from different CAs. Did Vault restart? |
| `tls: expired certificate` | The agent stopped renewing: `docker compose logs client`. Check the clock too. |
| `connection refused` | HAProxy is not listening yet, or `server` is restarting. |
| `config check FAILED` from the watcher | HAProxy rejected the new files and kept the old ones. The reason is printed above it. |
| `permission denied` on a file at startup | File modes in the Dockerfile or `tmpfs` options in Compose. |
| Anything strange after restarting `vault` | Dev mode lost everything. `make down`, then `make up`. |
| `service "client" is not running` | The stack is down, or something else recreated it. |

## 11. Reading the code

Follow this order. All of it is small.

1. [haproxy.cfg](server/haproxy.cfg): the security decision.
2. [vault/init.sh](vault/init.sh): who may get which certificate.
3. [server/agent.hcl](server/agent.hcl), then [watcher.sh](server/watcher.sh): how a certificate becomes live.
4. [go/server/main.go](go/server/main.go) and [proxyproto.go](go/server/proxyproto.go).
5. [go/client/main.go](go/client/main.go).
6. [docker-compose.yml](docker-compose.yml), the Dockerfiles and entrypoints: the packaging. Least important for the design.
7. [test.sh](test.sh): each section is one claim and the evidence for it.

For real servers, keep 1 to 5 as the design. Item 6 is simulation, and `vault/init.sh` needs a real Vault with
TLS, no root token in use, and a safer way to deliver `secret_id`.
