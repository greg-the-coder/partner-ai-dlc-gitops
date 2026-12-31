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

# Kiro CLI is installed in the image and signs in with the user's own Kiro
# account; the shared module writes the AWS MCP Server to
# ~/.kiro/settings/mcp.json for both Kiro CLI and the Kiro IDE.
module "workspace" {
  source                     = "./modules/aidlc-workspace"
  workspace_image            = var.workspace_image
  aws_region                 = var.aws_region
  default_cpu                = 4
  prebuild_instances         = var.prebuild_instances
  prebuild_schedule          = var.prebuild_schedule
  prebuild_timezone          = var.prebuild_timezone
  subdomain_apps             = var.subdomain_apps
  anthropic_gateway_provider = "bedrock-claude-sonnet"
  openai_gateway_provider    = "bedrock-mantle"
  kiro_ide                   = true
}

data "coder_workspace" "me" {}

# Trust the home folder in the Kiro IDE.
resource "coder_script" "kiro_trust" {
  count        = data.coder_workspace.me.start_count
  agent_id     = module.workspace.agent_id
  display_name = "Kiro: trust home folder"
  icon         = "/icon/kiro.svg"
  run_on_start = true
  script       = <<-EOT
    #!/bin/sh
    set -eu
    mkdir -p "$HOME/.kiro/settings"
    printf '{\n  "trustedFolders": ["/home/coder"]\n}\n' > "$HOME/.kiro/settings/trusted-workspaces.json"
  EOT
}

resource "coder_app" "kiro_cli" {
  agent_id     = module.workspace.agent_id
  slug         = "kiro-cli"
  display_name = "Kiro CLI"
  icon         = "/icon/kiro.svg"
  order        = 2
  open_in      = "slim-window"
  command      = <<-EOT
    cd "$HOME"
    kiro-cli
  EOT
}
