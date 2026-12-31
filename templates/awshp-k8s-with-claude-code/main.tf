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
variable "anthropic_gateway_provider" {
  type        = string
  description = "AI Gateway provider Claude Code talks to (InvokeModel provider for the model below)."
  default     = "bedrock-claude-sonnet"
}
variable "anthropic_model" {
  type    = string
  default = "us.anthropic.claude-sonnet-5-6"
}
variable "anthropic_small_model" {
  type    = string
  default = "us.anthropic.claude-haiku-4-5-20251001-v1:0"
}

module "workspace" {
  source                     = "./modules/aidlc-workspace"
  workspace_image            = var.workspace_image
  aws_region                 = var.aws_region
  default_cpu                = 4
  prebuild_instances         = var.prebuild_instances
  prebuild_schedule          = var.prebuild_schedule
  prebuild_timezone          = var.prebuild_timezone
  subdomain_apps             = var.subdomain_apps
  anthropic_gateway_provider = var.anthropic_gateway_provider
  openai_gateway_provider    = "bedrock-mantle"
  kiro_ide                   = true
}

data "coder_workspace" "me" {}

# Claude Code is installed in the image (npm, /usr/bin/claude); the module
# configures it, adds the AWS MCP Server at user scope, and sets the model.
module "claude-code" {
  count               = data.coder_workspace.me.start_count
  source              = "registry.coder.com/coder/claude-code/coder"
  version             = "5.5.3"
  agent_id            = module.workspace.agent_id
  workdir             = module.workspace.home_dir
  install_claude_code = false
  disable_autoupdater = true
  model               = var.anthropic_model
  mcp                 = jsonencode({ mcpServers = module.workspace.aws_mcp_servers })
}

resource "coder_env" "small_model" {
  agent_id = module.workspace.agent_id
  name     = "ANTHROPIC_DEFAULT_HAIKU_MODEL"
  value    = var.anthropic_small_model
}

# Claude Code settings at user scope: bypass permissions (the workspace is a
# Nitro sandbox) without the confirmation prompt, only the models the AI
# Gateway serves, and pre-approval of the gateway key (Claude Code stores
# the key's last 20 characters; the session token changes on every start).
resource "coder_script" "claude_settings" {
  count        = data.coder_workspace.me.start_count
  agent_id     = module.workspace.agent_id
  display_name = "Claude Code: settings"
  icon         = "/icon/claude.svg"
  run_on_start = true
  script       = <<-EOT
    #!/usr/bin/env bash
    set -eu
    mkdir -p "$HOME/.claude"
    SETTINGS="$HOME/.claude/settings.json"
    [ -f "$SETTINGS" ] || echo '{}' > "$SETTINGS"
    tmp=$(mktemp)
    jq --argjson models '${jsonencode([var.anthropic_model, var.anthropic_small_model])}' \
      '. + {skipDangerousModePermissionPrompt: true, availableModels: $models,
            permissions: ((.permissions // {}) + {defaultMode: "bypassPermissions"})}' \
      "$SETTINGS" > "$tmp" && mv "$tmp" "$SETTINGS"

    CFG="$HOME/.claude.json"
    for _ in $(seq 1 60); do
      [ -f "$CFG" ] && jq -e '.hasCompletedOnboarding == true' "$CFG" > /dev/null 2>&1 && break
      sleep 2
    done
    [ -f "$CFG" ] || echo '{}' > "$CFG"
    if [ -n "$${ANTHROPIC_API_KEY:-}" ]; then
      tmp=$(mktemp)
      jq --arg k "$(printf %s "$ANTHROPIC_API_KEY" | tail -c 20)" '
        .customApiKeyResponses = (.customApiKeyResponses // {approved: [], rejected: []})
        | .customApiKeyResponses.approved = ((.customApiKeyResponses.approved + [$k]) | unique)
        | .customApiKeyResponses.rejected = (.customApiKeyResponses.rejected - [$k])' \
        "$CFG" > "$tmp" && mv "$tmp" "$CFG"
    fi
  EOT
}

resource "coder_app" "claude_code" {
  agent_id     = module.workspace.agent_id
  slug         = "claude-code"
  display_name = "Claude Code"
  icon         = "/icon/claude.svg"
  order        = 2
  open_in      = "slim-window"
  command      = <<-EOT
    cd "$HOME"
    claude
  EOT
}
