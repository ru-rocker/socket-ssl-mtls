#!/bin/sh
# Idempotent Vault setup. TEST ONLY: dev-mode server, root token, plain HTTP.
set -eu

enabled() { vault "$1" list | grep -q "^$2/ "; }

# --- PKI: root CA -> intermediate CA ---
enabled secrets pki || vault secrets enable -path=pki pki
vault secrets tune -max-lease-ttl=87600h pki >/dev/null
vault list pki/issuers >/dev/null 2>&1 ||
  vault write pki/root/generate/internal common_name="mtls-test root CA" ttl=87600h >/dev/null

enabled secrets pki_int || vault secrets enable -path=pki_int pki
vault secrets tune -max-lease-ttl=43800h pki_int >/dev/null
if ! vault list pki_int/issuers >/dev/null 2>&1; then
  csr=$(vault write -field=csr pki_int/intermediate/generate/internal common_name="mtls-test intermediate CA")
  signed=$(vault write -field=certificate pki/root/sign-intermediate csr="$csr" ttl=43800h)
  root=$(vault read -field=certificate pki/cert/ca)
  # Importing the root too makes ca_chain contain intermediate + root.
  vault write pki_int/intermediate/set-signed certificate="$signed
$root" >/dev/null
fi

# --- PKI roles: each may issue exactly one name, for one key usage ---
role() { # name cn server_flag client_flag
  vault write "pki_int/roles/$1" allowed_domains="$2" allow_bare_domains=true \
    allow_subdomains=false allow_localhost=false allow_ip_sans=false \
    server_flag="$3" client_flag="$4" key_type=ec key_bits=256 ttl=5m max_ttl=1h >/dev/null
}
role mtls-server host-b true false
role mtls-client service-a false true

# --- AppRole: one role and one policy per host ---
enabled auth approle || vault auth enable approle

host() { # host pki_role
  printf 'path "pki_int/issue/%s" {\n  capabilities = ["update"]\n}\n' "$2" | vault policy write "$1" - >/dev/null
  vault write "auth/approle/role/$1" token_policies="$1" token_ttl=20m token_max_ttl=1h >/dev/null
  dir=/secrets/$1
  # Keep existing credentials while they still work.
  if [ -f "$dir/secret_id" ] && vault write auth/approle/login \
      role_id="$(cat "$dir/role_id")" secret_id="$(cat "$dir/secret_id")" >/dev/null 2>&1; then
    echo "$1: existing credentials still valid"
    return
  fi
  role_id=$(vault read -field=role_id "auth/approle/role/$1/role-id")
  secret_id=$(vault write -f -field=secret_id "auth/approle/role/$1/secret-id")
  rm -f "$dir/role_id" "$dir/secret_id"
  (umask 277; printf %s "$role_id" >"$dir/role_id"; printf %s "$secret_id" >"$dir/secret_id")
  echo "$1: wrote new credentials"
}
host host-a mtls-client
host host-b mtls-server
echo "vault init done"
