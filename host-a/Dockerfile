FROM golang:1.27.4-alpine AS build
WORKDIR /src
COPY go/ .
RUN CGO_ENABLED=0 go build -o /out/client ./client

FROM hashicorp/vault:2.2.2 AS vault

FROM debian:trixie-slim
RUN apt-get update && apt-get install -y --no-install-recommends openssl \
 && rm -rf /var/lib/apt/lists/* \
 && mkdir /etc/vault-agent \
 && useradd -r -u 10001 -U -M -s /usr/sbin/nologin vagent
COPY --from=vault /bin/vault /usr/local/bin/vault
COPY --from=build /out/client /usr/local/bin/
COPY --chmod=0755 host-a/entrypoint.sh /usr/local/bin/
COPY --chmod=0644 host-a/agent.hcl /etc/vault-agent/agent.hcl
USER vagent
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
