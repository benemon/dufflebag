#!/bin/sh
set -eu

# cgroup v2 refuses to delegate controllers from a cgroup that holds processes,
# and Nomad exits when it cannot.
mkdir -p /sys/fs/cgroup/init
echo $$ > /sys/fs/cgroup/init/cgroup.procs
sed 's/[^ ]* */+&/g' /sys/fs/cgroup/cgroup.controllers > /sys/fs/cgroup/cgroup.subtree_control

mkdir -p /run/podman
podman system service --time=0 unix:///run/podman/podman.sock &

# Nomad reads 0 MHz from an arm64 virtual machine and then places nothing.
cat > /etc/nomad.hcl <<HCL
bind_addr  = "0.0.0.0"
plugin_dir = "/opt/nomad/plugins"
client {
  network_interface = "eth0"
  cpu_total_compute = 4000
}
plugin "nomad-driver-podman" {}
vault {
  enabled               = true
  address               = "$VAULT_ADDR"
  jwt_auth_backend_path = "jwt-nomad"
  default_identity {
    aud = ["vault.io"]
    ttl = "1h"
  }
}
HCL
exec nomad agent -dev -config=/etc/nomad.hcl
