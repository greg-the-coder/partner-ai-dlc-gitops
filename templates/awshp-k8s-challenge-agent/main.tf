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

# AI agent development lab: Strands, LangGraph, LangChain, LlamaIndex and
# Bedrock AgentCore in the image's "Python (Agents)" Jupyter kernel
# (/opt/venvs/agents), AWS CDK/CLI, and code-server with Jupyter. Notebooks
# reach models through the AI Gateway with the Anthropic or OpenAI SDKs
# (ANTHROPIC_BASE_URL / OPENAI_BASE_URL), or Bedrock directly with boto3 and
# the workspace's Pod Identity role.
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
}
