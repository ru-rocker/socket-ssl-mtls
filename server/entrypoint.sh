#!/bin/bash
# Runs as the unprivileged "launcher" user and starts each service as its own user.
# /usr/local/bin/switch-user is setpriv with cap_setuid,cap_setgid, executable by launcher only.
set -u
run_as() { # user, command...
  local user=$1; shift
  exec switch-user --reuid="$user" --regid="$(id -g "$user")" --clear-groups --inh-caps=-all -- "$@"
}
run_as vagent env HOME=/tmp vault agent -config=/etc/vault-agent/agent.hcl &
run_as sockserver echo-server &
run_as haproxy watcher.sh &
wait -n # any service dying takes the container down, so Docker restarts it
echo "a service exited; stopping container" >&2
exit 1
