#!/bin/bash
# Runs as user haproxy: starts HAProxy in master-worker mode and reloads it when the PEMs change.
set -u
cfg=/etc/haproxy/haproxy.cfg
files=(/etc/mtls/server.pem /etc/mtls/ca-chain.pem)
log() { echo "[watcher] $(date -u +%FT%TZ) unix=$(date +%s) $*"; }
checksum() { cat "${files[@]}" | sha256sum; }

until [[ -s ${files[0]} && -s ${files[1]} ]]; do sleep 1; done
last=$(checksum)
haproxy -c -f "$cfg" || exit 1
haproxy -W -f "$cfg" &
master=$!
log "haproxy started master_pid=$master"

while kill -0 "$master" 2>/dev/null; do
  sleep 2
  [[ $(checksum) == "$last" ]] && continue
  sleep 1 # let the agent finish writing the second file
  new=$(checksum)
  if haproxy -c -f "$cfg"; then
    kill -USR2 "$master" # graceful reload: old worker drains, new worker takes new connections
    last=$new
    log "reloaded $(openssl x509 -in "${files[0]}" -noout -serial)"
  else
    log "config check FAILED, keeping the running configuration"
  fi
done
log "haproxy exited"
exit 1
