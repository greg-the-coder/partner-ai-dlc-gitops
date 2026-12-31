# Shared workspace for the AI-DLC templates: one EC2 Nitro sandbox pod per
# workspace (Deployment in coder-ws) with a ReadWriteOncePod EBS home volume,
# size and home-volume parameters, a prebuild preset, the Coder agent, AI
# Gateway environment, code-server, coder-login, the optional Kiro IDE link,
# and the AWS agent rules. Each template adds only its tool.
#
# Coder uploads only a template's own directory, so the deploy job copies
# this module into templates/<template>/modules/aidlc-workspace before it
# pushes the templates (templates/vendor-module.sh).
#
# Prebuild claims: names derive from the workspace ID, which survives a
# claim; nothing immutable depends on the owner; the agent token change on a
# claim doesn't replace the pod.

terraform {
  required_providers {
    coder = {
      source  = "coder/coder"
      version = ">= 2.20.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = ">= 3.6.0"
    }
  }
}

variable "workspace_image" {
  type        = string
  description = "Workspace container image (ECR, tagged with the deployed commit)."
}

variable "namespace" {
  type        = string
  description = "Kubernetes namespace for workspaces."
  default     = "coder-ws"
}

variable "aws_region" {
  type        = string
  description = "AWS Region of the deployment (AWS CLI, SDKs and the AWS MCP Server)."
}

variable "default_cpu" {
  type        = number
  description = "Default workspace size in vCPUs (2, 4 or 8); the preset uses it too."
  default     = 4
  validation {
    condition     = contains([2, 4, 8], var.default_cpu)
    error_message = "default_cpu must be 2, 4 or 8."
  }
}

variable "prebuild_instances" {
  type        = number
  description = "Prebuilt workspaces kept for the default preset (0 = none)."
  default     = 0
}

variable "prebuild_schedule" {
  type        = string
  description = "\"business-hours\" keeps prebuilds Monday to Friday 07:00-19:00 in prebuild_timezone and none otherwise; \"always\" keeps them at all times."
  default     = "business-hours"
  validation {
    condition     = contains(["business-hours", "always"], var.prebuild_schedule)
    error_message = "prebuild_schedule must be business-hours or always."
  }
}

variable "prebuild_timezone" {
  type        = string
  description = "IANA time zone of the prebuild schedule."
  default     = "America/Chicago"
}

variable "subdomain_apps" {
  type        = bool
  description = "Serve web apps on subdomains (needs a wildcard access URL, i.e. a custom domain)."
  default     = false
}

variable "anthropic_gateway_provider" {
  type        = string
  description = "AI Gateway provider for Anthropic-format requests (ANTHROPIC_BASE_URL); empty to skip."
  default     = ""
}

variable "openai_gateway_provider" {
  type        = string
  description = "AI Gateway provider for OpenAI-format requests (OPENAI_BASE_URL); empty to skip."
  default     = ""
}

variable "kiro_ide" {
  type        = bool
  description = "Add the Kiro IDE (desktop) link and its Jupyter extension, and write the AWS MCP Server to ~/.kiro/settings/mcp.json (also read by Kiro CLI)."
  default     = false
}

data "coder_workspace" "me" {}
data "coder_workspace_owner" "me" {}

locals {
  home_dir   = "/home/coder"
  access_url = trimsuffix(data.coder_workspace.me.access_url, "/")
  name       = "coder-${data.coder_workspace.me.id}"
  # 0 while the workspace is an unclaimed prebuild.
  owner_start_count = data.coder_workspace.me.is_prebuild ? 0 : data.coder_workspace.me.start_count
  cpu               = tonumber(data.coder_parameter.cpu.value)
  # Nitro sandbox VMs are sized by the pod's limits; 4 GiB per vCPU matches
  # the m7a/m6a nodes.
  memory_gib = local.cpu * 4
  labels = {
    "app.kubernetes.io/name"     = "coder-workspace"
    "app.kubernetes.io/instance" = local.name
    "app.kubernetes.io/part-of"  = "coder"
    "com.coder.workspace.id"     = data.coder_workspace.me.id
  }

  # The Agent Toolkit for AWS remote MCP Server through the SigV4 proxy
  # (pre-warmed in the image's /opt/uv-cache; keep the version in sync with
  # images/coder-workspace-base/Dockerfile). Some MCP clients start servers
  # with only the env listed here, so the EKS Pod Identity credential
  # endpoint and token file are set explicitly.
  aws_mcp_servers = {
    "aws-mcp" = {
      command = "uvx"
      args = [
        "mcp-proxy-for-aws==1.6.3",
        "https://aws-mcp.${var.aws_region}.api.aws/mcp",
        "--metadata", "AWS_REGION=${var.aws_region}",
      ]
      env = {
        AWS_REGION                             = var.aws_region
        AWS_DEFAULT_REGION                     = var.aws_region
        AWS_STS_REGIONAL_ENDPOINTS             = "regional"
        AWS_CONTAINER_CREDENTIALS_FULL_URI     = "http://169.254.170.23/v1/credentials"
        AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE = "/var/run/secrets/pods.eks.amazonaws.com/serviceaccount/eks-pod-identity-token"
        UV_CACHE_DIR                           = "/opt/uv-cache"
        FASTMCP_LOG_LEVEL                      = "ERROR"
      }
    }
  }

  # Seeded to ~/.coder/AGENTS.md, which the Coder agent shares with every
  # chat. Keep in sync with agent-toolkit/aws-agent-rules.md.
  aws_agent_rules = <<-RULES
    # AWS agent rules (Agent Toolkit for AWS)

    - Use the AWS MCP Server (aws-mcp) for AWS API calls and AWS documentation,
      so actions are attributable (aws:ViaAWSMCPService / aws:CalledViaAWSMCP)
      and audited in CloudTrail/CloudWatch.
    - Discover an Agent Toolkit skill for the task before starting; skills are
      discovered at runtime through the AWS MCP Server.
    - Verify APIs and defaults against current docs via the MCP server instead
      of relying on possibly-stale training data.
    - Prefer infrastructure as code (CDK / CloudFormation) over imperative CLI
      mutations for anything you intend to keep.
    - Shared demo account: treat production-like resources as read-only unless
      asked; propose destructive actions rather than executing them.
    - Default Region ${var.aws_region}. Tag resources Project=partner-ai-dlc,
      ManagedBy=agent; prefix demo resources with paidlc-.
  RULES
}

data "coder_parameter" "cpu" {
  name         = "cpu"
  display_name = "Workspace size"
  description  = "vCPUs and memory of the workspace's Nitro sandbox. Changes apply on the next start."
  type         = "number"
  form_type    = "radio"
  default      = var.default_cpu
  mutable      = true
  order        = 1
  option {
    name  = "2 vCPU, 8 GiB"
    value = 2
  }
  option {
    name  = "4 vCPU, 16 GiB"
    value = 4
  }
  option {
    name  = "8 vCPU, 32 GiB"
    value = 8
  }
}

data "coder_parameter" "home_size" {
  name         = "home_size"
  display_name = "Home volume (GiB)"
  description  = "Size of the persistent /home/coder volume. It can only grow; a change applies on the next start."
  type         = "number"
  default      = 30
  mutable      = true
  order        = 2
  validation {
    min       = 10
    max       = 500
    monotonic = "increasing"
  }
}

data "coder_workspace_preset" "standard" {
  name        = "Standard"
  description = "${var.default_cpu} vCPU, ${var.default_cpu * 4} GiB, 30 GiB home${var.prebuild_instances > 0 ? "; prebuilt for a fast start" : ""}"
  default     = true
  parameters = {
    (data.coder_parameter.cpu.name)       = tostring(var.default_cpu)
    (data.coder_parameter.home_size.name) = "30"
  }
  dynamic "prebuilds" {
    for_each = var.prebuild_instances > 0 ? [1] : []
    content {
      instances = var.prebuild_schedule == "always" ? var.prebuild_instances : 0
      expiration_policy {
        ttl = 86400
      }
      dynamic "scheduling" {
        for_each = var.prebuild_schedule == "business-hours" ? [1] : []
        content {
          timezone = var.prebuild_timezone
          schedule {
            cron      = "* 7-18 * * 1-5"
            instances = var.prebuild_instances
          }
        }
      }
    }
  }
}

resource "coder_agent" "dev" {
  arch = "amd64"
  os   = "linux"
  dir  = local.home_dir

  display_apps {
    vscode          = false
    vscode_insiders = false
    web_terminal    = true
    ssh_helper      = false
  }

  metadata {
    display_name = "CPU Usage"
    key          = "0_cpu_usage"
    script       = "coder stat cpu"
    interval     = 10
    timeout      = 1
  }
  metadata {
    display_name = "RAM Usage"
    key          = "1_ram_usage"
    script       = "coder stat mem"
    interval     = 10
    timeout      = 1
  }
  metadata {
    display_name = "Home Disk"
    key          = "2_home_disk"
    script       = "coder stat disk --path $HOME"
    interval     = 60
    timeout      = 1
  }

  startup_script = <<-EOT
    set -e
    mkdir -p "$HOME/.coder" "$HOME/.local/bin"
    echo '${base64encode(local.aws_agent_rules)}' | base64 -d > "$HOME/.coder/AGENTS.md"
  EOT
}

# AWS Region for the AWS CLI and SDKs (credentials come from EKS Pod
# Identity, injected into the pod).
resource "coder_env" "aws_region" {
  agent_id = coder_agent.dev.id
  name     = "AWS_REGION"
  value    = var.aws_region
}

resource "coder_env" "aws_default_region" {
  agent_id = coder_agent.dev.id
  name     = "AWS_DEFAULT_REGION"
  value    = var.aws_region
}

# AI Gateway: SDKs and CLIs authenticate with the workspace owner's Coder
# session token; the gateway calls Amazon Bedrock with coderd's own
# credentials. Routes are /api/v2/ai-gateway/<provider name>.
resource "coder_env" "anthropic_base_url" {
  count    = var.anthropic_gateway_provider != "" ? 1 : 0
  agent_id = coder_agent.dev.id
  name     = "ANTHROPIC_BASE_URL"
  value    = "${local.access_url}/api/v2/ai-gateway/${var.anthropic_gateway_provider}"
}

resource "coder_env" "anthropic_api_key" {
  count    = var.anthropic_gateway_provider != "" ? 1 : 0
  agent_id = coder_agent.dev.id
  name     = "ANTHROPIC_API_KEY"
  value    = data.coder_workspace_owner.me.session_token
}

resource "coder_env" "openai_base_url" {
  count    = var.openai_gateway_provider != "" ? 1 : 0
  agent_id = coder_agent.dev.id
  name     = "OPENAI_BASE_URL"
  value    = "${local.access_url}/api/v2/ai-gateway/${var.openai_gateway_provider}/v1"
}

resource "coder_env" "openai_api_key" {
  count    = var.openai_gateway_provider != "" ? 1 : 0
  agent_id = coder_agent.dev.id
  name     = "OPENAI_API_KEY"
  value    = data.coder_workspace_owner.me.session_token
}

module "coder-login" {
  count    = data.coder_workspace.me.start_count
  source   = "registry.coder.com/coder/coder-login/coder"
  version  = "1.1.1"
  agent_id = coder_agent.dev.id
}

# Long-running processes keep the environment they started with, and a
# claimed prebuild keeps its processes, so IDE servers start only once a
# user owns the workspace (the claim build adds them).
module "code-server" {
  count      = local.owner_start_count
  source     = "registry.coder.com/coder/code-server/coder"
  version    = "1.6.0"
  agent_id   = coder_agent.dev.id
  folder     = local.home_dir
  subdomain  = var.subdomain_apps
  order      = 0
  extensions = ["ms-toolsai.jupyter"]
  settings = {
    "security.workspace.trust.enabled" = false
  }
}

module "kiro" {
  count    = var.kiro_ide ? data.coder_workspace.me.start_count : 0
  source   = "registry.coder.com/coder/kiro/coder"
  version  = "1.2.3"
  agent_id = coder_agent.dev.id
  folder   = local.home_dir
  mcp      = jsonencode({ mcpServers = local.aws_mcp_servers })
  order    = 1
}

# The Kiro IDE downloads its remote server on first connect, so the Jupyter
# extension is installed then (a background poller waits for the server).
resource "coder_script" "kiro_jupyter_extension" {
  count              = var.kiro_ide ? local.owner_start_count : 0
  agent_id           = coder_agent.dev.id
  display_name       = "Kiro: Jupyter extension"
  icon               = "/icon/kiro.svg"
  run_on_start       = true
  start_blocks_login = false
  script             = <<-EOT
    #!/bin/sh
    set -eu
    EXT_ID="ms-toolsai.jupyter"
    SENTINEL="$HOME/.kiro-server/.jupyter-ext-installed"
    [ -f "$SENTINEL" ] && exit 0
    install_ext() {
      SRV=$(find "$HOME/.kiro-server/bin" -maxdepth 3 -type f -name kiro-server 2>/dev/null | head -1)
      [ -n "$SRV" ] || return 1
      "$SRV" --install-extension "$EXT_ID" && touch "$SENTINEL"
    }
    if ! install_ext; then
      (
        i=0
        while [ "$i" -lt 120 ]; do
          sleep 30
          install_ext && break
          i=$((i + 1))
        done
      ) > /tmp/kiro-jupyter-install.log 2>&1 &
    fi
  EOT
}

resource "kubernetes_persistent_volume_claim_v1" "home" {
  metadata {
    name      = "${local.name}-home"
    namespace = var.namespace
    labels    = local.labels
  }
  # WaitForFirstConsumer: the volume is created with the first pod.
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
}

resource "kubernetes_deployment_v1" "dev" {
  count            = data.coder_workspace.me.start_count
  wait_for_rollout = false

  # A prebuild claim gives the workspace a new agent token; keeping the
  # running pod (and its sandbox) makes the claim take seconds.
  lifecycle {
    ignore_changes = [spec[0].template[0].spec[0].container[0].env]
  }

  metadata {
    name      = local.name
    namespace = var.namespace
    labels    = local.labels
    annotations = {
      "com.coder.user.username" = data.coder_workspace_owner.me.name
    }
  }

  spec {
    replicas = 1
    selector {
      match_labels = local.labels
    }
    # One pod at a time: the home volume is ReadWriteOncePod.
    strategy {
      type = "Recreate"
    }
    template {
      metadata {
        labels = local.labels
        annotations = {
          "karpenter.sh/do-not-disrupt" = "true"
        }
      }
      spec {
        # EC2 Nitro sandbox on the nitro-sandbox node pool (the coder-ws
        # admission policy rejects anything else).
        runtime_class_name              = "isolated-sandbox"
        service_account_name            = "coder-ws"
        automount_service_account_token = false
        node_selector = {
          "karpenter.sh/nodepool" = "nitro-sandbox"
        }
        toleration {
          key      = "coder.com/node-pool"
          operator = "Equal"
          value    = "nitro-sandbox"
          effect   = "NoSchedule"
        }
        security_context {
          run_as_user     = 1000
          run_as_group    = 1000
          run_as_non_root = true
          fs_group        = 1000
        }
        container {
          name              = "dev"
          image             = var.workspace_image
          image_pull_policy = "IfNotPresent"
          command           = ["sh", "-c", coder_agent.dev.init_script]
          env {
            name  = "CODER_AGENT_TOKEN"
            value = coder_agent.dev.token
          }
          security_context {
            allow_privilege_escalation = false
          }
          # requests = limits: the sandbox VM boots at this size. Its root
          # and /tmp share a scratch disk sized by the ephemeral-storage
          # limit; the home volume is separate.
          resources {
            requests = {
              cpu                 = tostring(local.cpu)
              memory              = "${local.memory_gib}Gi"
              "ephemeral-storage" = "2Gi"
            }
            limits = {
              cpu                 = tostring(local.cpu)
              memory              = "${local.memory_gib}Gi"
              "ephemeral-storage" = "16Gi"
            }
          }
          volume_mount {
            name       = "home"
            mount_path = local.home_dir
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
  }
}

# Quota: a running workspace costs one credit per vCPU per day.
resource "coder_metadata" "workspace" {
  count       = data.coder_workspace.me.start_count
  resource_id = kubernetes_deployment_v1.dev[0].id
  daily_cost  = local.cpu
  item {
    key   = "size"
    value = "${local.cpu} vCPU, ${local.memory_gib} GiB"
  }
  item {
    key   = "image"
    value = var.workspace_image
  }
}

resource "coder_metadata" "home" {
  resource_id = kubernetes_persistent_volume_claim_v1.home.id
  hide        = true
  item {
    key   = "size"
    value = "${data.coder_parameter.home_size.value} GiB"
  }
}

output "agent_id" {
  value = coder_agent.dev.id
}

output "home_dir" {
  value = local.home_dir
}

output "access_url" {
  value = local.access_url
}

output "aws_mcp_servers" {
  description = "MCP server map (mcpServers format) for the AWS MCP Server."
  value       = local.aws_mcp_servers
}
