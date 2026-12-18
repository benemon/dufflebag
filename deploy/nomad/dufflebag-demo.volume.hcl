name      = "dufflebag-demo"
type      = "host"
plugin_id = "mkdir"

capability {
  access_mode     = "single-node-single-writer"
  attachment_mode = "file-system"
}

# PostgreSQL and Ceph each drop to their own user.
parameters {
  mode = "0755"
}
