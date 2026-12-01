#!/usr/bin/env bash
# End-to-end test. Starts from a clean stack and leaves it running (make down removes it).
set -uo pipefail
cd "$(dirname "$0")"
export CERT_TTL=${CERT_TTL:-5m}
if [[ -z ${TEE:-} ]]; then
  # Two runs share one stack and one log, and ruin each other.
  mkdir .test.lock 2>/dev/null || { echo "Another test run is active. If not, remove .test.lock"; exit 1; }
  trap 'rmdir .test.lock' EXIT
  trap 'exit 130' INT TERM
  TEE=1 ./test.sh 2>&1 | tee test-output.log
  exit "${PIPESTATUS[0]}"
fi

dc() { docker compose "$@"; }
RESULTS=()
FAILED=0
report() { # id, name, ok(0|1), detail
  local s=PASS
  [[ $3 == 0 ]] || { s=FAIL; FAILED=1; }
  echo "$s [$1] $2 -- $4"
  RESULTS+=("$(printf '%-3s | %-4s | %s' "$1" "$s" "$2")")
}
has() { [[ $1 == *"$2"* ]]; }
die() { echo "FAIL (setup): $*"; dc logs --no-color --tail 40; exit 1; }
section() { printf '\n=== %s ===\n' "$*"; }
ttl_seconds() {
  local n=${1%[smh]}
  case $1 in *h) echo $((n * 3600)) ;; *m) echo $((n * 60)) ;; *) echo "$n" ;; esac
}

hb_lines() { dc logs --no-color host-b | wc -l; }
hb_since() { sleep 1; dc logs --no-color host-b | tail -n +"$(($1 + 1))"; } # host-b log lines after mark $1
client() { dc exec -T host-a client -once "$@" 2>&1; }
serial() { # serial of the certificate host-b serves right now
  dc exec -T host-a sh -c 'openssl s_client -connect host-b:9443 -servername host-b -verify_return_error \
    -cert /etc/mtls/client.pem -key /etc/mtls/client.pem -CAfile /etc/mtls/ca-chain.pem </dev/null 2>/dev/null |
    openssl x509 -noout -serial 2>/dev/null' | tr -d '\r'
}
vadmin() { dc exec -T vault-init vault "$@"; } # root token; test fixtures only
issue() { # file-name, issue-path, cn, ttl -> key+cert bundle in host-a:/tmp
  vadmin write -field=certificate "$2" common_name="$3" ttl="$4" format=pem_bundle |
    dc exec -T host-a sh -c "umask 077; cat > /tmp/$1" || die "cannot issue $1"
}
container_state() { docker inspect -f '{{.Name}} started={{.State.StartedAt}} restarts={{.RestartCount}}' $(dc ps -aq | sort); }

docker info >/dev/null 2>&1 || { echo "Docker is not available. Stopping."; exit 1; }
make -s .env || exit 1

section "Clean start (CERT_TTL=$CERT_TTL)"
dc down -v --remove-orphans || exit 1
dc build --quiet || exit 1
dc up -d --wait --wait-timeout 120 || die "stack did not start"
for _ in $(seq 60); do client >/dev/null && break; sleep 1; done

section "Versions"
dc exec -T host-b haproxy -vv
for s in vault host-a host-b; do echo "$s: $(dc exec -T "$s" vault version)"; done
echo "Go build image: $(docker run --rm golang:1.27.4-alpine go version)"
docker version --format 'Docker Engine {{.Server.Version}}'
dc version

section "1. Happy path"
out=$(client); rc=$?; echo "$out"
[[ $rc == 0 ]] && has "$out" 'echo from host-b [cn=service-a]: msg 1'
report 1 "service-a connects and gets an echo" $? "exit=$rc"

# Long-lived probe for test 7: -hold never reconnects, so every line it logs is one TCP connection.
hold_start=$(date +%s)
dc exec -d host-a sh -c 'exec client -hold -interval 2s >/tmp/hold.log 2>&1'
state_before=$(container_state)
serials=("$(serial)")
echo "initial served ${serials[0]}"

section "S. Setup checks"
fp() { vadmin read -field=certificate pki/cert/ca; vadmin read -field=certificate pki_int/cert/ca; }
before=$(fp)
out=$(dc exec -T vault-init sh /init.sh 2>&1); rc=$?; echo "$out"
[[ $rc == 0 && $(fp) == "$before" ]] && has "$out" 'host-a: existing credentials still valid' && has "$out" 'host-b: existing credentials still valid'
report S1 "init script is idempotent (re-run keeps CAs and credentials)" $? "exit=$rc"

ok=0
for pair in host-a:mtls-client:service-a:mtls-server:host-b host-b:mtls-server:host-b:mtls-client:service-a; do
  IFS=: read -r h own own_cn other other_cn <<<"$pair"
  out=$(dc exec -T -u vagent -e VAULT_ADDR=http://vault:8200 -e HOME=/tmp "$h" sh -c "
    export VAULT_TOKEN=\$(vault write -field=token auth/approle/login role_id=@/secrets/role_id secret_id=@/secrets/secret_id)
    vault write pki_int/issue/$own common_name=$own_cn ttl=1m >/dev/null && echo OWN-OK
    vault write pki_int/issue/$other common_name=$other_cn ttl=1m 2>&1 >/dev/null
    vault write pki_int/issue/$own common_name=service-x ttl=1m 2>&1 >/dev/null" 2>&1)
  echo "-- $h"; echo "$out"
  has "$out" OWN-OK && has "$out" 'Code: 403' && has "$out" 'common name service-x not allowed by this role' || ok=1
done
report S2 "AppRole policy: each host issues only from its own role and name" $ok "see output above"

ok=0
for s in vault vault-init host-a host-b; do
  id=$(dc ps -q "$s")
  cfg=$(docker inspect -f 'user={{.Config.User}} readonly={{.HostConfig.ReadonlyRootfs}} capdrop={{.HostConfig.CapDrop}} capadd={{.HostConfig.CapAdd}} mounts={{range .Mounts}}{{.Source}} {{end}}' "$id")
  [[ -n $cfg ]] || ok=1
  procs=$(dc exec -T "$s" sh -c 'for p in /proc/[0-9]*; do awk "/^Uid:/{u=\$2} /^CapEff:/{c=\$2} /^Name:/{n=\$2} END{if(n) print n\" uid=\"u\" capeff=\"c}" $p/status 2>/dev/null; done')
  echo "-- $s: $cfg"; echo "$procs"
  has "$cfg" 'readonly=true' && has "$cfg" 'capdrop=[ALL]' && ! has "$cfg" docker.sock || ok=1
  [[ -n $procs ]] && ! grep -qE 'uid=0 |capeff=0*[1-9a-f]' <<<"$procs" || ok=1
done
report S3 "non-root, no effective capabilities, read-only rootfs, no Docker socket" $ok "see output above"

section "2. No client certificate"
mark=$(hb_lines); out=$(client -cert ''); rc=$?; log=$(hb_since "$mark")
echo "$out"; grep handshake-failed <<<"$log"
[[ $rc != 0 ]] && has "$out" 'certificate required' && has "$log" 'handshake-failed'
report 2 "no client certificate is refused at the handshake" $? "client got TLS alert 'certificate required'"

# Test-only identities, issued with the root token.
vadmin write pki_int/roles/mtls-test allowed_domains=service-a,service-x allow_bare_domains=true \
  server_flag=false client_flag=true key_type=ec key_bits=256 max_ttl=1h >/dev/null || die "test role"
vadmin secrets enable -path=pki_other pki >/dev/null || die "second CA mount"
vadmin write pki_other/root/generate/internal common_name="some other CA" ttl=24h >/dev/null || die "second CA"
vadmin write pki_other/roles/other allowed_domains=service-a allow_bare_domains=true \
  server_flag=false client_flag=true key_type=ec key_bits=256 >/dev/null || die "second CA role"
issue x.pem pki_int/issue/mtls-test service-x 10m
issue other.pem pki_other/issue/other service-a 10m

section "3. Valid certificate, CN not on the allowlist"
ver=$(dc exec -T host-a openssl verify -purpose sslclient -CAfile /etc/mtls/ca-chain.pem -untrusted /tmp/x.pem /tmp/x.pem 2>&1)
dc exec -T host-a openssl x509 -in /tmp/x.pem -noout -subject -issuer; echo "$ver"
mark=$(hb_lines); out=$(client -cert /tmp/x.pem); rc=$?; log=$(hb_since "$mark")
echo "$out"; grep -E 'service-x' <<<"$log"
has "$ver" OK && [[ $rc != 0 ]] && ! has "$out" 'reply=' && has "$log" 'cn="service-x" verify=0' && ! has "$log" 'caller_cn="service-x"'
report 3 "valid certificate with CN service-x is rejected" $? "HAProxy verified it, closed it; the server never saw it"

section "4. Certificate from a different CA"
dc exec -T host-a openssl x509 -in /tmp/other.pem -noout -subject -issuer
mark=$(hb_lines); out=$(client -cert /tmp/other.pem); rc=$?; log=$(hb_since "$mark")
echo "$out"; grep handshake-failed <<<"$log"
[[ $rc != 0 ]] && has "$out" 'unknown certificate authority' && has "$log" 'handshake-failed'
report 4 "certificate signed by a different CA is refused" $? "client got TLS alert 'unknown certificate authority'"

section "5. Expired certificate"
issue short.pem pki_int/issue/mtls-test service-a 20s
out=$(client -cert /tmp/short.pem); ctl=$?; echo "before expiry: $out"
sleep 25
dc exec -T host-a openssl x509 -in /tmp/short.pem -noout -subject -enddate; date -u
mark=$(hb_lines); out=$(client -cert /tmp/short.pem); rc=$?; log=$(hb_since "$mark")
echo "after expiry: $out"; grep handshake-failed <<<"$log"
[[ $ctl == 0 && $rc != 0 ]] && has "$out" 'expired certificate' && has "$log" 'handshake-failed'
report 5 "expired certificate is refused" $? "accepted before expiry (exit=$ctl), refused after"

section "8. Unix socket protection"
poke() { dc exec -T -u "$1" host-b sh -c 'echo "direct connection without haproxy" | socat -t2 - UNIX-CONNECT:/run/app/echo.sock' 2>&1; }
out=$(poke nobody); rc=$?; echo "nobody: exit=$rc $out"
[[ $rc != 0 ]] && has "$out" 'Permission denied'; a=$?
# uid 10099 with group haproxy passes the file permissions, so only SO_PEERCRED can stop it.
mark=$(hb_lines); out=$(poke 10099:haproxy); log=$(hb_since "$mark"); echo "uid 10099, group haproxy: reply='$out'"; echo "$log" | grep rejected
! has "$out" 'echo from' && has "$log" 'rejected peer uid=10099 (SO_PEERCRED)'; b=$?
# Control: the haproxy uid passes SO_PEERCRED and fails only later, on the missing PROXY header.
mark=$(hb_lines); out=$(poke haproxy); log=$(hb_since "$mark"); echo "$log" | grep rejected
has "$log" 'rejected peer uid=99: bad PROXY v2 header'; c=$?
[[ $a$b$c == 000 ]]
report 8 "Unix socket: filesystem permissions and SO_PEERCRED" $? "nobody=$a other-uid=$b haproxy-control=$c (0=expected)"

section "9. PROXY protocol v2 caller CN"
log=$(dc logs --no-color host-b); line=$(grep -m1 'accepted peer uid=99 .*caller_cn="service-a"' <<<"$log")
echo "$line"
[[ -n $line ]]
report 9 "server learns the caller CN via send-proxy-v2-ssl-cn" $? "shown in the server log"

section "6. Rotation (waiting for two certificate changes, about one TTL)"
deadline=$(($(date +%s) + $(ttl_seconds "$CERT_TTL") * 2 + 120))
while ((${#serials[@]} < 3 && $(date +%s) < deadline)); do
  sleep 10
  s=$(serial)
  if [[ -n $s && $s != "${serials[${#serials[@]} - 1]}" ]]; then
    serials+=("$s"); echo "$(date -u +%T) new served $s"
  fi
done
state_after=$(container_state)
printf '%s\n' "${serials[@]}"; echo "$state_after"
log=$(dc logs --no-color host-b); grep '\[watcher\]' <<<"$log"
((${#serials[@]} >= 3)) && [[ $(printf '%s\n' "${serials[@]}" | sort -u | wc -l) -ge 3 && $state_before == "$state_after" ]]
report 6 "served certificate rotates at least twice with no container restart" $? "$((${#serials[@]} - 1)) rotations observed at TTL $CERT_TTL"

section "7. Long-lived connection across reloads"
sleep 8
hold=$(dc exec -T host-a cat /tmp/hold.log); log=$(dc logs --no-color host-b)
alive=$(dc exec -T host-a sh -c 'for p in /proc/[0-9]*; do tr "\0" " " <$p/cmdline 2>/dev/null | grep -q "^client -hold" && echo yes; done' | head -1)
conn=$(sed -n 's/.*connected conn=\([^ ]*\).*/\1/p' <<<"$hold")
first_reload=$(sed -n 's/.*\[watcher\] .* unix=\([0-9]*\) reloaded.*/\1/p' <<<"$log" | awk -v t="$hold_start" '$1>t' | head -1)
reloads=$(sed -n 's/.*\[watcher\] .* unix=\([0-9]*\) reloaded.*/\1/p' <<<"$log" | awk -v t="$hold_start" '$1>t' | wc -l | tr -d ' ')
last_reply=$(sed -n 's/.*unix=\([0-9]*\) reply=.*/\1/p' <<<"$hold" | tail -1)
after=$(awk -F'unix=' -v t="${first_reload:-9999999999}" '/reply=/ && $2+0 > t' <<<"$hold" | wc -l | tr -d ' ')
head -3 <<<"$hold"; echo ...; tail -3 <<<"$hold"
echo "conn=$conn reloads_since_connect=$reloads first_reload=$first_reload last_reply=$last_reply replies_after_first_reload=$after probe_alive=${alive:-no}"
[[ -n $conn && $(wc -l <<<"$conn") -eq 1 && ${alive:-no} == yes ]] && ! has "$hold" ERROR &&
  ((reloads >= 2 && after > 0 && last_reply > first_reload)) &&
  [[ $(grep -c "accepted .*src=$conn " <<<"$log") == 1 ]] && ! has "$log" "closed src=$conn "
report 7 "one TCP connection keeps echoing across rotation reloads" $? "$conn survived $reloads reloads"

section "S4. service-a reconnects with renewed certificates"
log=$(dc logs --no-color host-a)
grep -E 'connected conn|rotating|ERROR' <<<"$log"
expiries=$(sed -n 's/.* connected conn=.* cert_expires=\([^ ]*\) .*/\1/p' <<<"$log" | sort -u | wc -l | tr -d ' ')
errs_after=$(awk '/ connected conn=/{c=1} c && /ERROR/' <<<"$log" | wc -l | tr -d ' ')
((expiries >= 2 && errs_after == 0)) && has "$log" 'rotating conn='
report S4 "service-a reconnects with a newer certificate before expiry" $? "$expiries distinct client certs, $errs_after errors after first connect"

section "Result"
echo "ID  | Res  | Case"
printf '%s\n' "${RESULTS[@]}" | sort -V
((FAILED == 0)) && echo "ALL PASS" || echo "SOME CASES FAILED"
exit $FAILED
