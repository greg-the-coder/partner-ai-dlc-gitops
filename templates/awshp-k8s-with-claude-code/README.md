---
display_name: Claude Code
description: Claude Code workspace in an EC2 Nitro sandbox, routed through the Coder AI Gateway, with the Agent Toolkit for AWS MCP Server, AWS CLI/CDK, Node.js, and Amazon Bedrock access.
icon: ../../../site/static/icon/k8s.png
maintainer_github: coder
verified: true
tags: [kubernetes, nitro-sandbox, ai, claude, claude-code, coder-ai-gateway, bedrock]
---

# Kubernetes with Claude Code

A Coder workspace in an **EC2 Nitro sandbox** on Amazon EKS with the
[Claude Code](https://coder.com/docs/claude-code) AI assistant. The home directory is
persisted on **Amazon EBS** so work survives workspace restarts.

## Capabilities

### AI assistant
- **Claude Code** CLI (`@anthropic-ai/claude-code`), opened from the **Claude Code** app
  tile (a launcher `coder_app`) or the web terminal. Coder Tasks integration was dropped in
  the Coder 2.36.0 upgrade (and by claude-code module v5), so Claude Code runs as an
  interactive CLI rather than a Tasks web app.
- **Coder AI Gateway** routing — Claude Code *and* the notebook SDKs send every model
  request through the **Coder AI Gateway**
  (`ANTHROPIC_BASE_URL = <access_url>/api/v2/ai-gateway/bedrock-claude-sonnet`), authenticated with the
  user's Coder session token. The gateway forwards to the admin-configured Amazon Bedrock
  provider (default **Claude Sonnet 5.6**, `us.anthropic.claude-sonnet-5-6`) using the
  control plane's centrally-held credentials — no AWS keys or `CLAUDE_CODE_USE_BEDROCK` in
  the workspace — so all usage is governed and observable by the **Coder AI Governance
  Add-On** (prompts, spend, and tool calls appear in Coder AI Session logs).
  > Requires Coder v2.32+ with the Coder AI Governance Add-On enabled on the deployment.
- **MCP** (Model Context Protocol) — the
  [Agent Toolkit for AWS](https://aws.amazon.com/products/developer-tools/agent-toolkit-for-aws/)
  **AWS MCP Server** is added to Claude Code at user
  scope, reached over stdio via `uvx mcp-proxy-for-aws` (SigV4). One managed,
  remote endpoint provides AWS API access (`call_aws`), live AWS
  documentation/API-reference search, runtime-discoverable skills, and a
  sandboxed Python tool — superseding the former AWS Labs servers (IaC,
  pricing, Serverless, CloudWatch). Calls use the workspace's EKS Pod Identity credentials.
  > SigV4 (local proxy) is used in the workspace because it is headless and
  > already has Pod Identity credentials; the org-level Coder Agents chat connects to
  > the same AWS MCP Server anonymously for docs + skills (OAuth is not usable
  > for a server-side MCP registration — AWS Sign-in DCR rejects its callback
  > URL). An earlier remote `aws-mcp`
  > attempt was removed after `-32602` handshake failures and is re-introduced
  > here pinned to a known-good proxy version against the regional endpoint.

### Notebooks & agent SDKs (Coder AI Gateway)
The template points the Python agent SDKs at the **Coder AI Gateway** (via agent-wide
`coder_env`) so notebook LLM calls are governed by the **Coder AI Governance Add-On** too.
The agent kernel (`Python (Agents)`) inherits:

- `ANTHROPIC_BASE_URL` → `<access_url>/api/v2/ai-gateway/bedrock-claude-sonnet`
- `OPENAI_BASE_URL` → `<access_url>/api/v2/ai-gateway/bedrock-mantle/v1`

- `ANTHROPIC_API_KEY`, `OPENAI_API_KEY` → the user's Coder session token

> The path segment (`bedrock-claude-sonnet` / `bedrock-mantle`) is the **AI Gateway provider name**
> from `ai-providers/`, not the API type — the gateway routes
> `/api/v2/ai-gateway/<provider-name>/`.

So Anthropic- and OpenAI-protocol clients route through the gateway with no extra
config:

```python
# Anthropic protocol -> gateway -> Bedrock provider
from langchain_anthropic import ChatAnthropic
llm = ChatAnthropic(model="us.anthropic.claude-sonnet-5-6")

# OpenAI protocol -> gateway -> Bedrock (OpenAI-compatible) provider
from langchain_openai import ChatOpenAI
llm = ChatOpenAI(model="openai.gpt-5.6-terra")
```

> **Bedrock SigV4 is not gateway-routable.** The AI Gateway only exposes OpenAI- and
> Anthropic-compatible endpoints, so `boto3` `bedrock-runtime`, `langchain-aws`
> `ChatBedrock`, and `llama-index-llms-bedrock` still call Amazon Bedrock **directly**
> via the workspace IAM role. Use the Anthropic/OpenAI clients above to route a
> notebook through the gateway.

### Developer environment
- **code-server** (VS Code in the browser) and **Kiro IDE** web app
- Web terminal
- Node.js 20 LTS, AWS CLI v2, AWS CDK
- Playwright (headless Chromium) for web access
- Python 3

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
- **Image:** [`images/coder-workspace-claude-code/Dockerfile`](../../images/coder-workspace-claude-code/Dockerfile)

## Parameters

| Parameter | Default | Options |
|-----------|---------|---------|
| Workspace size | 4 vCPU, 16 GiB | 2 vCPU/8 GiB, 4 vCPU/16 GiB, 8 vCPU/32 GiB |
| Home volume (GiB) | 30 | 10–500, can only grow |

## Notes
- Tools installed outside `/home/coder` are part of the container image; rebuild the image to
  add system packages. Files under `/home/coder` persist across restarts.
- The OpenAI client libraries (`openai`, `langchain-openai`, `llama-index-llms-openai`) used
  for the gateway's OpenAI-compatible path are baked into the shared base image
  (`images/coder-workspace-base/Dockerfile`); rebuild the workspace images (a new `RepositoryCommit`)
  to pick them up on the pre-baked `Python (Agents)` kernel.
- For building and deploying AI agents to AWS, the [`awshp-k8s-challenge-agent`](../awshp-k8s-challenge-agent)
  template ships the agent frameworks + AWS deploy tooling (also optimized for Coder Agents).
