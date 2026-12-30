terraform {
  required_providers {
    coder = {
      source  = "coder/coder"
      version = "2.20.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.38"
    }
  }
}

# Phase 0 spike S6: Agent Relay (Claude Code) template. Ephemeral Nitro
# sandbox, emptyDir home, DNS-allowlisted egress (coder.com/egress=allowlist),
# prebuilds, runner ordered after setup.

provider "kubernetes" {}

data "coder_workspace" "me" {}

data "coder_workspace_preset" "relay" {
  name    = "Agent Relay"
  default = true
  prebuilds {
    instances = 1
    expiration_policy {
      ttl = 3600
    }
  }
}

resource "coder_agent" "main" {
  os   = "linux"
  arch = "amd64"
  dir  = "/home/coder"
  metadata {
    key          = "agent_relay_status"
    display_name = "Session"
    script       = module.claude_code_runner.status_metadata_script
    interval     = 10
    timeout      = 5
  }
  metadata {
    key          = "agent_relay_session_attached"
    display_name = "Session attached"
    script       = module.claude_code_runner.session_attached_metadata_script
    interval     = 30
    timeout      = 5
  }
}

resource "coder_script" "setup" {
  agent_id     = coder_agent.main.id
  display_name = "Workspace setup"
  run_on_start = true
  timeout      = 120
  script       = <<-EOT
    #!/bin/sh
    set -e
    git config --global user.name "Coder Agent Relay"
    git config --global user.email "agent-relay@example.invalid"
  EOT
}

module "claude_code_runner" {
  source          = "registry.coder.com/coder/agent-relay-claude-code/coder"
  version         = "1.1.1"
  agent_id        = coder_agent.main.id
  install_cli     = true
  additional_args = ["--use-anthropic-git-proxy", "--configure-git", "--push-outcome-on-release"]
}

data "coder_script_order" "relay_runner" {
  rule {
    phase = "start"
    run   = ["module.claude_code_runner"]
    after = ["coder_script.setup"]
  }
}

locals {
  name = "coder-${data.coder_workspace.me.id}"
}

resource "kubernetes_pod_v1" "main" {
  count = data.coder_workspace.me.start_count
  lifecycle {
    ignore_changes = [spec[0].container[0].env, metadata[0].labels]
  }
  metadata {
    name      = local.name
    namespace = "coder-ws"
    labels = {
      "app.kubernetes.io/name" = "coder-workspace"
      "com.coder.workspace.id" = data.coder_workspace.me.id
      "coder.com/egress"       = "allowlist"
    }
  }
  spec {
    runtime_class_name              = "isolated-sandbox"
    service_account_name            = "coder-ws"
    automount_service_account_token = false
    node_selector = {
      "karpenter.sh/nodepool"           = "nitro-sandbox"
      "eks.amazonaws.com/nitro-sandbox" = "true"
    }
    toleration {
      key      = "coder.com/node-pool"
      operator = "Equal"
      value    = "nitro-sandbox"
      effect   = "NoSchedule"
    }
    security_context {
      run_as_user  = 1000
      run_as_group = 1000
      fs_group     = 1000
    }
    container {
      name    = "dev"
      image   = "ghcr.io/coder/agent-relay-workspace:latest"
      command = ["sh", "-c", coder_agent.main.init_script]
      env {
        name  = "CODER_AGENT_TOKEN"
        value = coder_agent.main.token
      }
      resources {
        requests = { cpu = "2", memory = "4Gi" }
        limits   = { cpu = "2", memory = "4Gi" }
      }
      volume_mount {
        name       = "home"
        mount_path = "/home/coder"
      }
    }
    volume {
      name = "home"
      empty_dir {}
    }
  }
}
