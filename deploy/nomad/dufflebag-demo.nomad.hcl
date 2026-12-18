variable "image" {
  type    = string
  default = "quay.io/benjamin_holmes/dufflebag:v0.5.7"
}

variable "datacenters" {
  type    = list(string)
  default = ["dc1"]
}

variable "port" {
  type    = number
  default = 8443
}

variable "vault_addr" {
  type = string
}

variable "vault_role" {
  type    = string
  default = "dufflebag-demo"
}

variable "vault_namespace" {
  type        = string
  description = "Vault Enterprise namespace holding the role and the transit mount. Empty for the root namespace."
  default     = ""
}

# Nomad variable nomad/jobs/dufflebag-demo holds: database_password,
# s3_access_key, s3_secret_key, tls_cert, tls_key, vault_ca.
job "dufflebag-demo" {
  datacenters = var.datacenters

  group "dufflebag" {
    # Created from dufflebag-demo.volume.hcl.
    volume "data" {
      type            = "host"
      source          = "dufflebag-demo"
      access_mode     = "single-node-single-writer"
      attachment_mode = "file-system"
    }

    network {
      port "https" {
        static = var.port
        to     = 8443
      }
    }

    service {
      name     = "dufflebag-demo"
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

    # The other tasks join this task's network namespace, so it starts first
    # and publishes dufflebag's port. Group mode = "bridge" would need the CNI
    # plugins, and a host firewall can keep it from a Vault on the same host.
    # The driver cannot restart a container whose namespace is in use, so when
    # this task stops, Nomad replaces the allocation.
    task "postgres" {
      driver = "podman"

      lifecycle {
        hook    = "prestart"
        sidecar = true
      }

      config {
        image   = "docker.io/library/postgres:17-alpine"
        args    = ["postgres", "-c", "listen_addresses=127.0.0.1"]
        ports   = ["https"]
        volumes = ["local/roles.sh:/docker-entrypoint-initdb.d/roles.sh"]
      }

      volume_mount {
        volume      = "data"
        destination = "/data"
      }

      env {
        POSTGRES_DB          = "dufflebag"
        POSTGRES_INITDB_ARGS = "--auth-host=scram-sha-256"
        PGDATA               = "/data/postgres"
      }

      # PostgreSQL reads the password only when it creates the data directory.
      template {
        destination = "secrets/env"
        env         = true
        change_mode = "noop"
        data        = <<-EOF
        {{ with nomadVar "nomad/jobs/dufflebag-demo" }}POSTGRES_PASSWORD={{ .database_password.Value | toJSON }}{{ end }}
        EOF
      }

      template {
        destination = "local/roles.sh"
        data        = <<-EOF
        psql -v ON_ERROR_STOP=1 -U postgres -d dufflebag -v password="$POSTGRES_PASSWORD" <<'SQL'
        CREATE ROLE dufflebag LOGIN PASSWORD :'password' NOSUPERUSER NOBYPASSRLS;
        ALTER DATABASE dufflebag OWNER TO dufflebag;
        ALTER ROLE postgres PASSWORD NULL;
        SQL
        EOF
      }

      resources {
        cpu    = 200
        memory = 256
      }
    }

    task "ceph" {
      driver = "podman"

      config {
        image        = "quay.io/benjamin_holmes/ceph-aio:v20"
        network_mode = "task:postgres"
        entrypoint   = ["/bin/sh", "/local/start.sh"]
      }

      volume_mount {
        volume      = "data"
        destination = "/data"
      }

      # The dashboard also listens on 8443.
      env {
        ENABLE_DASHBOARD = "false"
        ENABLE_RBD       = "false"
        ENABLE_CEPHFS    = "false"
      }

      template {
        destination = "secrets/env"
        env         = true
        data        = <<-EOF
        {{ with nomadVar "nomad/jobs/dufflebag-demo" }}
        S3_ACCESS_KEY={{ .s3_access_key.Value | toJSON }}
        S3_SECRET_KEY={{ .s3_secret_key.Value | toJSON }}
        {{ end }}
        EOF
      }

      template {
        destination = "local/start.sh"
        data        = <<-EOF
        set -e
        mkdir -p /data/ceph/lib /data/ceph/etc
        rm -rf /var/lib/ceph /etc/ceph
        ln -s /data/ceph/lib /var/lib/ceph
        ln -s /data/ceph/etc /etc/ceph
        sh /local/bucket.sh &
        exec /entrypoint.sh
        EOF
      }

      # Signature version 2, because the image's curl predates a working
      # --aws-sigv4.
      template {
        destination = "local/bucket.sh"
        data        = <<-EOF
        until /scripts/healthcheck.sh >/dev/null; do sleep 2; done
        until radosgw-admin user info --uid=dufflebag >/dev/null 2>&1; do
          radosgw-admin user create --uid=dufflebag --display-name=dufflebag \
            --access-key="$S3_ACCESS_KEY" --secret-key="$S3_SECRET_KEY" >/dev/null || sleep 2
        done
        until
          date=$(date -uR)
          signature=$(printf 'PUT\n\n\n%s\n/dufflebag' "$date" |
            openssl dgst -sha1 -hmac "$S3_SECRET_KEY" -binary | base64)
          curl -fsS -X PUT -H "Date: $date" \
            -H "Authorization: AWS $S3_ACCESS_KEY:$signature" http://127.0.0.1:8000/dufflebag
        do sleep 2; done
        EOF
      }

      resources {
        cpu    = 1000
        memory = 2048
      }
    }

    task "dufflebag" {
      driver = "podman"

      # It exits until PostgreSQL answers and the bucket exists.
      restart {
        attempts = 60
        interval = "10m"
        delay    = "5s"
        mode     = "delay"
      }

      config {
        image        = var.image
        network_mode = "task:postgres"
        cap_drop     = ["all"]
        security_opt = ["no-new-privileges"]
      }

      vault {
        role      = var.vault_role
        namespace = var.vault_namespace
      }

      env {
        DFBG_HTTP_ADDR               = ":8443"
        DFBG_TLS_CERT_FILE           = "/secrets/tls.crt"
        DFBG_TLS_KEY_FILE            = "/secrets/tls.key"
        DFBG_SCANNER_ADAPTER         = "osv"
        DFBG_KEY_PROVIDER            = "vault"
        DFBG_VAULT_ADDR              = var.vault_addr
        DFBG_VAULT_CACERT            = "/local/vault-ca.pem"
        DFBG_VAULT_TRANSIT_NAMESPACE = var.vault_namespace
        DFBG_VAULT_TRANSIT_MOUNT     = "transit"
        DFBG_VAULT_TRANSIT_KEY       = "dufflebag-demo"
        DFBG_OBJECT_STORAGE_ENDPOINT = "http://127.0.0.1:8000"
        DFBG_OBJECT_STORAGE_REGION   = "us-east-1"
        DFBG_OBJECT_STORAGE_BUCKET   = "dufflebag"
      }

      template {
        destination = "secrets/env"
        env         = true
        data        = <<-EOF
        {{ with nomadVar "nomad/jobs/dufflebag-demo" }}
        DFBG_DATABASE_URL={{ printf "postgres://dufflebag:%s@127.0.0.1:5432/dufflebag?sslmode=disable" (urlquery .database_password.Value) | toJSON }}
        DFBG_OBJECT_STORAGE_ACCESS_KEY={{ .s3_access_key.Value | toJSON }}
        DFBG_OBJECT_STORAGE_SECRET_KEY={{ .s3_secret_key.Value | toJSON }}
        {{ end }}
        EOF
      }

      template {
        destination = "secrets/tls.crt"
        data        = "{{ with nomadVar \"nomad/jobs/dufflebag-demo\" }}{{ .tls_cert }}{{ end }}"
      }

      template {
        destination = "secrets/tls.key"
        data        = "{{ with nomadVar \"nomad/jobs/dufflebag-demo\" }}{{ .tls_key }}{{ end }}"
      }

      template {
        destination = "local/vault-ca.pem"
        data        = "{{ with nomadVar \"nomad/jobs/dufflebag-demo\" }}{{ .vault_ca }}{{ end }}"
      }

      resources {
        cpu    = 200
        memory = 768
      }
    }
  }
}
