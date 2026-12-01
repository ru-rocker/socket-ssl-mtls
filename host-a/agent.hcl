vault {
  address = "http://vault:8200" # TEST ONLY: use https in production
}

auto_auth {
  method "approle" {
    config = {
      role_id_file_path                   = "/secrets/role_id"
      secret_id_file_path                 = "/secrets/secret_id"
      remove_secret_id_file_after_reading = false
    }
  }
}

template_config {
  lease_renewal_threshold = 0.5 # re-issue at about half of CERT_TTL
}

# Both templates make the identical secret call, so the agent issues one certificate for both.
template {
  destination = "/etc/mtls/client.pem"
  perms       = "0400"
  contents    = <<EOT
{{ with secret "pki_int/issue/mtls-client" "common_name=service-a" (printf "ttl=%s" (env "CERT_TTL")) -}}
{{ .Data.private_key }}
{{ .Data.certificate }}
{{ range .Data.ca_chain }}{{ . }}
{{ end }}{{ end }}
EOT
}

template {
  destination = "/etc/mtls/ca-chain.pem"
  perms       = "0400"
  contents    = <<EOT
{{ with secret "pki_int/issue/mtls-client" "common_name=service-a" (printf "ttl=%s" (env "CERT_TTL")) -}}
{{ range .Data.ca_chain }}{{ . }}
{{ end }}{{ end }}
EOT
}
