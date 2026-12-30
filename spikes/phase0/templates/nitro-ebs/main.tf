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

# Phase 0 spike template: one Nitro sandbox pod with a ReadWriteOncePod EBS
# home volume, plus a prebuild preset (Premium) to test claims.

provider "kubernetes" {}

data "coder_workspace" "me" {}
data "coder_workspace_owner" "me" {}

data "coder_parameter" "home_size" {
  name         = "home_size"
  display_name = "Home volume (GiB)"
  type         = "number"
  default      = 30
  mutable      = true
}

data "coder_workspace_preset" "default" {
  name    = "Default"
  default = true
  parameters = {
    home_size = "30"
  }
  prebuilds {
    instances = 1
    expiration_policy {
      ttl = 86400
    }
  }
}

resource "coder_agent" "main" {
  os   = "linux"
  arch = "amd64"
  dir  = "/home/coder"
  metadata {
    key          = "kernel"
    display_name = "Kernel"
    script       = "uname -r"
    interval     = 600
    timeout      = 5
  }
}

locals {
  # Names derive from the workspace ID, which survives a prebuild claim.
  name = "coder-${data.coder_workspace.me.id}"
  labels = {
    "app.kubernetes.io/name"       = "coder-workspace"
    "com.coder.workspace.id"       = data.coder_workspace.me.id
    "com.coder.workspace.prebuild" = tostring(data.coder_workspace_owner.me.name == "prebuilds")
  }
}

resource "kubernetes_persistent_volume_claim_v1" "home" {
  metadata {
    name      = "${local.name}-home"
    namespace = "coder-ws"
    labels    = local.labels
  }
  wait_until_bound = false
  spec {
    access_modes       = ["ReadWriteOncePod"]
    storage_class_name = "coder-ws-gp3"
    resources {
      requests = {
        storage = "${data.coder_parameter.home_size.value}Gi"
      }
    }
  }
  lifecycle {
    ignore_changes = all
  }
}

resource "kubernetes_pod_v1" "main" {
  count = data.coder_workspace.me.start_count
  # A prebuild claim changes the agent token and the prebuild label; ignoring
  # them keeps the running pod (and its sandbox) instead of replacing it.
  lifecycle {
    ignore_changes = [spec[0].container[0].env, metadata[0].labels]
  }
  metadata {
    name      = local.name
    namespace = "coder-ws"
    labels    = local.labels
  }
  spec {
    runtime_class_name              = "isolated-sandbox"
    service_account_name            = "coder-ws"
    automount_service_account_token = false
    # The isolated-sandbox RuntimeClass adds eks.amazonaws.com/nitro-sandbox to
    # the pod's nodeSelector; listing it here avoids drift that would force a
    # pod replacement on every build, including prebuild claims.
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
      image   = "codercom/enterprise-base:ubuntu"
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
      persistent_volume_claim {
        claim_name = kubernetes_persistent_volume_claim_v1.home.metadata[0].name
      }
    }
  }
}
