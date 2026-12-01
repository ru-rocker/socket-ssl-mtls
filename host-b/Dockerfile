FROM golang:1.27.4-alpine AS build
WORKDIR /src
COPY go/ .
RUN go test ./... && CGO_ENABLED=0 go build -o /out/echo-server ./server

FROM hashicorp/vault:2.2.2 AS vault

FROM haproxy:3.4.9
USER root
RUN apt-get update && apt-get install -y --no-install-recommends libcap2-bin openssl socat \
 && rm -rf /var/lib/apt/lists/* \
 && mkdir /etc/vault-agent /etc/haproxy \
 && groupadd -g 10000 launcher \
 && useradd -r -u 10000 -g launcher -M -s /usr/sbin/nologin launcher \
 && useradd -r -u 10001 -U -M -s /usr/sbin/nologin vagent \
 && useradd -r -u 10002 -U -M -s /usr/sbin/nologin sockserver \
 && install -o root -g launcher -m 0750 /usr/bin/setpriv /usr/local/bin/switch-user \
 && setcap cap_setuid,cap_setgid+ep /usr/local/bin/switch-user
COPY --from=vault /bin/vault /usr/local/bin/vault
COPY --from=build /out/echo-server /usr/local/bin/
COPY --chmod=0755 host-b/entrypoint.sh host-b/watcher.sh /usr/local/bin/
COPY --chmod=0644 host-b/haproxy.cfg /etc/haproxy/haproxy.cfg
COPY --chmod=0644 host-b/agent.hcl /etc/vault-agent/agent.hcl
USER launcher
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD []
