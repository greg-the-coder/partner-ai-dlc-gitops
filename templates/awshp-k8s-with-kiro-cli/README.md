---
display_name: Kiro CLI
description: EC2 Nitro sandbox workspace with the Kiro CLI AI assistant, the Agent Toolkit for AWS MCP Server, AWS CLI/CDK, Node.js, and Amazon Bedrock access.
icon: ../../../site/static/icon/k8s.png
maintainer_github: coder
verified: true
tags: [kubernetes, nitro-sandbox, ai, kiro, kiro-cli, bedrock, mcp]
---

# Kubernetes with Kiro CLI

A Coder workspace in an **EC2 Nitro sandbox** on Amazon EKS with the
[Kiro CLI](https://kiro.dev/docs) AI assistant. The home directory is persisted on
**Amazon EBS** so installed tools and work survive workspace restarts.

## Capabilities

### AI assistant
- **Kiro CLI** (`kiro-cli`) for interactive, command-line AI development
- **Kiro IDE** web app
- **MCP** (Model Context Protocol) support — pre-seeded `~/.kiro/settings/mcp.json`
  with the [Agent Toolkit for AWS](https://aws.amazon.com/products/developer-tools/agent-toolkit-for-aws/)
  **AWS MCP Server**, reached over stdio via `uvx mcp-proxy-for-aws` (SigV4).
  One managed, remote endpoint provides AWS API access (`call_aws`), live AWS
  documentation/API-reference search, runtime-discoverable skills, and a
  sandboxed Python tool — superseding the former AWS Labs servers
  (docs, IaC, pricing, Serverless, CloudWatch). Calls use the workspace's EKS Pod Identity credentials.
- **Amazon Bedrock** access via the workspace IAM role

### Developer environment
- **code-server** (VS Code in the browser)
- **Kiro CLI** app tile
- Web terminal
- Node.js 20 LTS, AWS CLI v2, AWS CDK

## Runtime & infrastructure

- **Compute:** a Kubernetes Deployment in its own **EC2 Nitro sandbox** (`isolated-sandbox`
  RuntimeClass) on the `nitro-sandbox` node pool: a hardware-isolated microVM with its own
  kernel, suited to untrusted or agent-generated code. Requests equal limits; Auto Mode keeps
  the node while the workspace runs.
- **Storage:** an encrypted EBS volume (`coder-ws-gp3`, `ReadWriteOncePod`) at `/home/coder`;
  it persists across restarts and can be grown.
- **Prebuilds:** the **Standard** preset keeps the stack's `PrebuildsPerTemplate` workspaces
  ready (business hours by default), so a new workspace is usually claimed, not built.
- **Cost:** each vCPU counts as one quota credit against the user's `WorkspaceQuotaPerUser`.
- **Image:** [`images/coder-workspace-kiro-cli/Dockerfile`](../../images/coder-workspace-kiro-cli/Dockerfile)

## Parameters

| Parameter | Default | Options |
|-----------|---------|---------|
| Workspace size | 4 vCPU, 16 GiB | 2 vCPU/8 GiB, 4 vCPU/16 GiB, 8 vCPU/32 GiB |
| Home volume (GiB) | 30 | 10–500, can only grow |

## Getting started
1. Create a workspace from this template.
2. Open the **Kiro CLI** app and sign in.
3. Open code-server or Kiro and use `kiro-cli chat` in the terminal.

## Notes
- Tools installed outside `/home/coder` are part of the container image; rebuild the image to
  add system packages. Files under `/home/coder` persist across restarts.
- For building and deploying AI agents to AWS, the [`awshp-k8s-challenge-agent`](../awshp-k8s-challenge-agent)
  template ships the agent frameworks + AWS deploy tooling (also optimized for Coder Agents).
