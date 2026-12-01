#!/bin/bash
set -u
HOME=/tmp vault agent -config=/etc/vault-agent/agent.hcl &
(
  until [[ -s /etc/mtls/client.pem && -s /etc/mtls/ca-chain.pem ]]; do sleep 1; done
  exec client
) &
wait -n
echo "a process exited; stopping container" >&2
exit 1
