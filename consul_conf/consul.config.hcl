# ----------------------------------------
# Consul Agent Configuration
# ----------------------------------------
# Static settings live here. Per-node values and secrets come from .env via
# CONSUL_LOCAL_CONFIG in docker-compose-consul.yaml (written by the image
# entrypoint to /consul/config/local.json): node_name, bootstrap_expect and
# the ACL tokens. retry_join is passed as CLI flags from CONSUL_RETRY_JOIN.

datacenter = "dc1"
data_dir   = "/consul/data"
server     = true

# Network: the container is on a single network (scp-net), so 0.0.0.0 resolves
# to exactly one private address. Attaching a second network requires an
# explicit bind_addr / advertise_addr.
bind_addr   = "0.0.0.0"
client_addr = "0.0.0.0"

ports {
  http     = 8500
  https    = -1
  grpc     = 8502
  serf_lan = 8301
  server   = 8300
}

ui_config {
  enabled = true
}

# ACLs: everything is denied unless a token grants it. Tokens are created by
# scripts/init-consul-acl.sh; the UI needs a token to log in.
# Consul DNS (8600) also answers only what the anonymous token may read, i.e.
# nothing — use the HTTP API with a token for discovery.
acl {
  enabled                  = true
  default_policy           = "deny"
  # Keep serving cached ACL decisions if the leader is unreachable.
  down_policy              = "extend-cache"
  # Persist tokens set via `consul acl set-agent-token` across restarts.
  enable_token_persistence = true
}

log_level = "INFO"
log_json  = true

enable_script_checks = false
check_update_interval = "5m"

recursors = []

telemetry {
  prometheus_retention_time = "60s"
  disable_hostname          = true
}
