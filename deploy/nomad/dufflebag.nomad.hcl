variable "image" {
  type    = string
  default = "quay.io/benjamin_holmes/dufflebag:v0.5.7"
}

variable "datacenters" {
  type    = list(string)
  default = ["dc1"]
}

variable "vault_addr" {
  type = string
}

variable "vault_auth_mount" {
  type    = string
  default = "jwt-nomad"
}

variable "vault_role" {
  type    = string
  default = "dufflebag"
}

variable "vault_namespace" {
  type        = string
  description = "Vault Enterprise namespace holding the role and the transit mount. Empty for the root namespace."
  default     = ""
}

variable "object_storage_endpoint" {
  type = string
}

variable "object_storage_bucket" {
  type = string
}

# Nomad variable nomad/jobs/dufflebag holds: database_url, s3_access_key,
# s3_secret_key, tls_cert, tls_key, vault_ca.
job "dufflebag" {
  datacenters = var.datacenters

  group "dufflebag" {
    # With mode = "bridge", a host firewall that admits only LAN sources drops
    # traffic to a Vault on the same host.
    network {
      port "https" {
        static = 8443
        to     = 8443
      }
    }

    service {
      name     = "dufflebag"
      port     = "https"
      provider = "nomad"

      # /sys/health answers 501 until the instance is initialized, which would
      # hide the first-run wizard.
      check {
        type            = "http"
        protocol        = "https"
        tls_skip_verify = true
        path            = "/"
        interval        = "10s"
        timeout         = "2s"
      }
    }

    task "migrate" {
      driver = "podman"

      lifecycle {
        hook = "prestart"
      }

      config {
        image        = var.image
        args         = ["migrate"]
        cap_drop     = ["all"]
        security_opt = ["no-new-privileges"]
      }

      template {
        destination = "secrets/env"
        env         = true
        data        = <<-EOF
        {{ with nomadVar "nomad/jobs/dufflebag" }}DFBG_DATABASE_URL={{ .database_url.Value | toJSON }}{{ end }}
        EOF
      }

      resources {
        cpu    = 100
        memory = 128
      }
    }

    task "dufflebag" {
      driver = "podman"

      config {
        image        = var.image
        ports        = ["https"]
        cap_drop     = ["all"]
        security_opt = ["no-new-privileges"]
      }

      # With a vault block, Nomad fails the allocation when it cannot renew the
      # token. The server logs in again by itself.
      identity {
        name     = "vault"
        aud      = ["vault.io"]
        ttl      = "1h"
        file     = true
        filepath = "secrets/vault.jwt"
      }

      env {
        DFBG_HTTP_ADDR               = ":8443"
        DFBG_TLS_CERT_FILE           = "/secrets/tls.crt"
        DFBG_TLS_KEY_FILE            = "/secrets/tls.key"
        DFBG_SCANNER_ADAPTER         = "osv"
        DFBG_SCANNER_RUN_RETENTION   = "720h"
        DFBG_KEY_PROVIDER            = "vault"
        DFBG_VAULT_ADDR              = var.vault_addr
        DFBG_VAULT_CACERT            = "/local/vault-ca.pem"
        DFBG_VAULT_AUTH_METHOD       = "jwt"
        DFBG_VAULT_JWT_ROLE          = var.vault_role
        DFBG_VAULT_JWT_MOUNT         = var.vault_auth_mount
        DFBG_VAULT_JWT_FILE          = "/secrets/vault.jwt"
        DFBG_VAULT_TRANSIT_NAMESPACE = var.vault_namespace
        DFBG_VAULT_TRANSIT_MOUNT     = "transit"
        DFBG_VAULT_TRANSIT_KEY       = "dufflebag"
        DFBG_OBJECT_STORAGE_ENDPOINT = var.object_storage_endpoint
        DFBG_OBJECT_STORAGE_REGION   = "us-east-1"
        DFBG_OBJECT_STORAGE_BUCKET   = var.object_storage_bucket
      }

      template {
        destination = "secrets/env"
        env         = true
        data        = <<-EOF
        {{ with nomadVar "nomad/jobs/dufflebag" }}
        DFBG_DATABASE_URL={{ .database_url.Value | toJSON }}
        DFBG_OBJECT_STORAGE_ACCESS_KEY={{ .s3_access_key.Value | toJSON }}
        DFBG_OBJECT_STORAGE_SECRET_KEY={{ .s3_secret_key.Value | toJSON }}
        {{ end }}
        EOF
      }

      template {
        destination = "secrets/tls.crt"
        data        = "{{ with nomadVar \"nomad/jobs/dufflebag\" }}{{ .tls_cert }}{{ end }}"
      }

      template {
        destination = "secrets/tls.key"
        data        = "{{ with nomadVar \"nomad/jobs/dufflebag\" }}{{ .tls_key }}{{ end }}"
      }

      template {
        destination = "local/vault-ca.pem"
        data        = "{{ with nomadVar \"nomad/jobs/dufflebag\" }}{{ .vault_ca }}{{ end }}"
      }

      resources {
        cpu    = 200
        memory = 768
      }
    }
  }
}
