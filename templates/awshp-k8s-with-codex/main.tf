terraform {
  required_providers {
    coder = {
      source  = "coder/coder"
      version = "2.20.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "3.6.0"
    }
  }
}

# In-cluster credentials of the external provisioner (namespaced Role in
# coder-ws).
provider "kubernetes" {}

# Set by the GitOps sync (templates/main.tf).
variable "workspace_image" {
  type = string
}
variable "aws_region" {
  type = string
}
variable "prebuild_instances" {
  type    = number
  default = 0
}
variable "prebuild_schedule" {
  type    = string
  default = "business-hours"
}
variable "prebuild_timezone" {
  type    = string
  default = "America/Chicago"
}
variable "subdomain_apps" {
  type    = bool
  default = false
}
variable "openai_gateway_provider" {
  type        = string
  description = "AI Gateway provider Codex talks to (Bedrock Mantle, Responses API)."
  default     = "bedrock-mantle"
}
variable "openai_model" {
  type    = string
  default = "openai.gpt-5.6-terra"
}

module "workspace" {
  source                     = "./modules/aidlc-workspace"
  workspace_image            = var.workspace_image
  aws_region                 = var.aws_region
  default_cpu                = 2
  prebuild_instances         = var.prebuild_instances
  prebuild_schedule          = var.prebuild_schedule
  prebuild_timezone          = var.prebuild_timezone
  subdomain_apps             = var.subdomain_apps
  anthropic_gateway_provider = "bedrock-claude-sonnet"
  openai_gateway_provider    = var.openai_gateway_provider
}

data "coder_workspace" "me" {}

locals {
  # Codex reads OPENAI_API_KEY (the owner's Coder session token, set by the
  # shared module) and talks to the AI Gateway with the Responses API.
  #   web_search = "disabled": Bedrock rejects Codex's hosted web_search tool.
  #   sandbox_mode = "danger-full-access": the workspace is a Nitro sandbox
  #     and has no bubblewrap for Codex's own sandbox.
  #   daemon_auto_start = false: the standalone binary can't start Codex's
  #     background daemon.
  codex_base_config = <<-TOML
    model_provider = "aigateway"
    model          = "${var.openai_model}"
    web_search     = "disabled"
    sandbox_mode   = "danger-full-access"

    [features]
    daemon_auto_start = false

    [model_providers.aigateway]
    name     = "Coder AI Gateway (Amazon Bedrock)"
    base_url = "${module.workspace.access_url}/api/v2/ai-gateway/${var.openai_gateway_provider}/v1"
    env_key  = "OPENAI_API_KEY"
    wire_api = "responses"

    [projects."/home/coder"]
    trust_level = "trusted"
  TOML

  # Codex starts MCP servers with only the env listed here.
  aws_mcp        = module.workspace.aws_mcp_servers["aws-mcp"]
  codex_mcp_toml = <<-TOML
    [mcp_servers.aws-mcp]
    command = "${local.aws_mcp.command}"
    args = ${jsonencode(local.aws_mcp.args)}
    env = { ${join(", ", [for k, v in local.aws_mcp.env : "${k} = \"${v}\""])} }
  TOML
}

module "codex" {
  count            = data.coder_workspace.me.start_count
  source           = "registry.coder.com/coder-labs/codex/coder"
  version          = "5.5.2"
  agent_id         = module.workspace.agent_id
  workdir          = module.workspace.home_dir
  install_codex    = true
  codex_version    = "0.159.2"
  base_config_toml = local.codex_base_config
  mcp              = local.codex_mcp_toml
}

# Fails the start if the pinned Codex CLI rejects the generated
# configuration (with --listen off, a valid config ends with "no transport
# configured").
resource "coder_script" "validate_codex_config" {
  count              = data.coder_workspace.me.start_count
  agent_id           = module.workspace.agent_id
  display_name       = "Validate Codex configuration"
  icon               = "/icon/openai.svg"
  run_on_start       = true
  start_blocks_login = true
  depends_on         = [module.codex]
  script             = <<-EOT
    #!/bin/sh
    set -eu
    output="$(mktemp)"
    trap 'rm -f "$output"' EXIT
    attempts=0
    until command -v codex > /dev/null 2>&1 && codex --version > /dev/null 2>&1 \
      && grep -q '^model_provider = "aigateway"' "$HOME/.codex/config.toml" 2> /dev/null; do
      attempts=$((attempts + 1))
      [ "$attempts" -ge 120 ] && { echo "Timed out waiting for the Codex install." >&2; exit 1; }
      sleep 1
    done
    attempts=0
    while :; do
      set +e
      codex app-server --strict-config --listen off > "$output" 2>&1
      status=$?
      set -e
      if [ "$status" -eq 1 ] && grep -qF 'no transport configured' "$output"; then
        echo "Codex configuration is valid for $(codex --version)."
        exit 0
      fi
      if grep -qF 'Text file busy' "$output" && [ "$attempts" -lt 30 ]; then
        attempts=$((attempts + 1))
        sleep 1
        continue
      fi
      cat "$output" >&2
      exit "$status"
    done
  EOT
}

resource "coder_app" "codex" {
  agent_id     = module.workspace.agent_id
  slug         = "codex"
  display_name = "Codex"
  icon         = "/icon/openai.svg"
  order        = 2
  open_in      = "slim-window"
  command      = <<-EOT
    cd "$HOME"
    codex --no-daemon
  EOT
}
