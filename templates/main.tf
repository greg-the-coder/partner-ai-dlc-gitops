# GitOps for the AI-DLC Coder templates. The deploy job
# (deploy/coder-deploy.sh, sync_templates) runs this after copying
# modules/aidlc-workspace into each template directory, with state in the
# stack's S3 bucket and a token of the aidlc-gitops service account.

terraform {
  required_version = ">= 1.11"
  backend "s3" {}
  required_providers {
    coderd = {
      source  = "coder/coderd"
      version = "0.0.31"
    }
  }
}

variable "coder_url" {
  type = string
}
variable "coder_token" {
  type      = string
  sensitive = true
}
variable "repository_commit" {
  type        = string
  description = "Deployed commit: the workspace image tag and the template version message."
}
variable "image_repository_prefix" {
  type        = string
  description = "ECR prefix of the workspace images, <registry>/aidlc-<env>."
}
variable "aws_region" {
  type = string
}
variable "prebuild_instances" {
  type        = number
  description = "Prebuilt workspaces per template (0 = none)."
  default     = 0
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

provider "coderd" {
  url   = var.coder_url
  token = var.coder_token
}

data "coderd_organization" "default" {
  is_default = true
}

locals {
  image = { for name in ["claude-code", "kiro-cli", "challenge"] :
    name => "${var.image_repository_prefix}/coder-workspace-${name}:${var.repository_commit}"
  }
  templates = {
    "awshp-k8s-base-claudecode" = {
      directory      = "awshp-k8s-with-claude-code"
      display_name   = "Claude Code"
      description    = "Claude Code through the Coder AI Gateway (Amazon Bedrock), with code-server, the Kiro IDE link and the AWS MCP Server, in an EC2 Nitro sandbox."
      icon           = "/icon/claude.svg"
      image          = local.image["claude-code"]
      agents_allowed = false
    }
    "awshp-k8s-base-codex" = {
      directory    = "awshp-k8s-with-codex"
      display_name = "OpenAI Codex"
      description  = "OpenAI Codex CLI through the Coder AI Gateway (OpenAI models on Amazon Bedrock), with code-server and the AWS MCP Server, in an EC2 Nitro sandbox."
      icon         = "/icon/openai.svg"
      # The Claude Code image also has Node.js and uv for Codex.
      image          = local.image["claude-code"]
      agents_allowed = false
    }
    "awshp-k8s-base-kirocli" = {
      directory      = "awshp-k8s-with-kiro-cli"
      display_name   = "Kiro CLI"
      description    = "Kiro CLI and the Kiro IDE link, with code-server and the AWS MCP Server, in an EC2 Nitro sandbox."
      icon           = "/icon/kiro.svg"
      image          = local.image["kiro-cli"]
      agents_allowed = false
    }
    "awshp-k8s-challenge-agent" = {
      directory      = "awshp-k8s-challenge-agent"
      display_name   = "AI Agent Development"
      description    = "Build AI agents for AWS (Strands, LangGraph, LangChain, LlamaIndex, Bedrock AgentCore) in Jupyter and code-server, in an EC2 Nitro sandbox. Coder Agents can use it."
      icon           = "/icon/jupyter.svg"
      image          = local.image["challenge"]
      agents_allowed = true
    }
  }
}

resource "coderd_template" "workspace" {
  for_each       = local.templates
  name           = each.key
  display_name   = each.value.display_name
  description    = each.value.description
  icon           = each.value.icon
  agents_allowed = each.value.agents_allowed
  # Stop idle workspaces after 8 hours (activity extends it).
  default_ttl_ms = 8 * 60 * 60 * 1000

  # Every user can create workspaces from every template; the per-user quota
  # (the Everyone group's allowance, set by the deploy job) limits how many
  # run at once.
  acl = {
    groups = [{
      id   = data.coderd_organization.default.id
      role = "use"
    }]
    users = []
  }

  versions = [{
    directory = "./${each.value.directory}"
    active    = true
    message   = "Commit ${substr(var.repository_commit, 0, 12)}"
    tf_vars = [
      { name = "workspace_image", value = each.value.image },
      { name = "aws_region", value = var.aws_region },
      { name = "prebuild_instances", value = tostring(var.prebuild_instances) },
      { name = "prebuild_schedule", value = var.prebuild_schedule },
      { name = "prebuild_timezone", value = var.prebuild_timezone },
      { name = "subdomain_apps", value = tostring(var.subdomain_apps) },
    ]
  }]
}

output "templates" {
  value = { for k, t in coderd_template.workspace : k => t.id }
}
