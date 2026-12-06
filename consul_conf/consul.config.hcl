# ----------------------------------------
# Consul Agent Configuration
# ----------------------------------------

# Agent identity
datacenter = "dc1"
node_name  = "consul-server-1"

# Data directory
data_dir = "/consul/data"

# Agent mode
server           = true
bootstrap_expect = 1

# Network configuration
bind_addr   = "0.0.0.0"
client_addr = "0.0.0.0"

# Ports
ports {
  http     = 8500
  https    = -1
  grpc     = 8502
  serf_lan = 8301
  server   = 8300
}

# Web UI
ui_config {
  enabled = true
}

# Logging
log_level = "INFO"
log_json  = true

# Service registration
enable_script_checks = false

# Health checks
check_update_interval = "5m"

# DNS
recursors = []

# Telemetry
telemetry {
  prometheus_retention_time = "60s"
  disable_hostname = true
}
