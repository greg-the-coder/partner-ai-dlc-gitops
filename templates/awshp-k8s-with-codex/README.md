---
display_name: OpenAI Codex
description: OpenAI Codex CLI workspace in an EC2 Nitro sandbox, routed through the Coder AI Gateway (GPT-5.6 Terra on Amazon Bedrock), with the Agent Toolkit for AWS MCP Server, AWS CLI/CDK, Node.js, and Amazon Bedrock access.
icon: ../../../site/static/icon/k8s.png
maintainer_github: coder
verified: true
tags: [kubernetes, nitro-sandbox, ai, openai, codex, coder-ai-gateway, bedrock]
---

# Kubernetes with OpenAI Codex

A Coder workspace in an **EC2 Nitro sandbox** on Amazon EKS with the
[OpenAI Codex](https://github.com/openai/codex) CLI. The home directory is
persisted on **Amazon EBS** so work survives workspace restarts. This mirrors the
Claude Code template, swapping the assistant for Codex routed through the Coder AI
Gateway.

## Capabilities

### AI assistant
- **Codex** CLI (installed by the `coder-labs/codex` module), opened from the **Codex**
  app tile (a launcher `coder_app`) or the web terminal.
- **Coder AI Gateway** routing — Codex sends every model request through the
  **Coder AI Gateway** via the `bedrock-mantle` provider
  (`OPENAI_BASE_URL = <access_url>/api/v2/ai-gateway/bedrock-mantle/v1`), authenticated
  with the user's Coder session token (`OPENAI_API_KEY`). The gateway forwards to the
  admin-configured Amazon Bedrock provider (default **GPT-5.6 Terra**,
  `openai.gpt-5.6-terra`) using the control plane's centrally-held credentials — no AWS
  keys in the workspace — so all usage is governed and observable by the **Coder AI
  Governance Add-On** (prompts, spend, and tool calls appear in Coder AI Session logs).
  > Requires Coder v2.32+ with the Coder AI Governance Add-On enabled on the deployment.
- **MCP** (Model Context Protocol) — the same
  [Agent Toolkit for AWS](https://aws.amazon.com/products/developer-tools/agent-toolkit-for-aws/)
  **AWS MCP Server** as the Claude Code template is
  configured for Codex (native `[mcp_servers.*]` TOML), reached over stdio via
  `uvx mcp-proxy-for-aws` (SigV4). One managed, remote endpoint provides AWS API
  access (`call_aws`), live docs/API-reference search, runtime-discoverable
  skills, and a sandboxed Python tool — superseding the former AWS Labs servers
  (IaC, pricing, Serverless, CloudWatch). The configuration
  explicitly forwards the workspace's EKS Pod Identity credentials variables to each MCP process;
  Codex 0.159.2 starts stdio MCP servers with only their configured environment, so
  forwarding is required for the proxy to obtain AWS credentials.
  > SigV4 (local proxy) is used in the workspace because it is headless; the
  > org-level Coder Agents chat connects to the same AWS MCP Server anonymously
  > for docs + skills (OAuth is not usable for a server-side MCP registration —
  > AWS Sign-in DCR rejects its callback URL). An earlier remote `aws-mcp`
  > attempt was removed after `-32602`
  > handshake failures (Codex, an rmcp client, was hit hardest) and is
  > re-introduced here pinned to a known-good proxy version.

### Codex configuration notes
The template bakes a `config.toml` (via the module's `base_config_toml`) tuned for the
Bedrock-backed gateway. Non-obvious settings and why they are required:

- `wire_api = "responses"` — Codex ≥ 0.153 dropped the `"chat"` wire API; the Bedrock
  OpenAI endpoint serves the **Responses API** for GPT-5.6, verified through the gateway.
- `web_search = "disabled"` — Codex attaches a hosted `web_search` tool by default, which
  Amazon Bedrock's OpenAI endpoint rejects ("web search is not supported for this
  request"); disabling it lets turns complete.
- `sandbox_mode = "danger-full-access"` — the workspace is an EC2 Nitro sandbox
  (already a sandbox) and lacks `bubblewrap`, which Codex's `workspace-write` OS sandbox
  requires; without this the shell/exec tool fails ("sandbox launcher lacks bwrap").
- **Pinned Codex CLI (`0.159.2`)** — the template pins and tests the CLI version because
  Codex configuration fields can change between releases. Workspace startup validates the
  generated `config.toml` with this pinned binary before login is allowed. The standalone
  release does not contain the complete local package required by Codex's shared background
  daemon, so the template disables daemon auto-start and launches Codex with `--no-daemon`.

> The path segment (`bedrock-mantle`) is the **AI Gateway provider name** from
> `ai-providers/`, not the API type — the gateway routes `/api/v2/ai-gateway/<provider-name>/`.

### Known limitation — the `/model` command
Codex's `/model` picker lists its built-in model lineup. This deployment routes through
the Coder AI Gateway, which **only** serves the configured model
(`openai.gpt-5.6-terra`), so selecting any other entry makes the gateway reject the
request and **breaks the session**. Codex 0.159.2 exposes no supported setting to disable
or restrict the picker, so as a stopgap the template writes a note into the workspace
`AGENTS.md` telling the agent and the user not to use `/model` (changing the reasoning
effort for the current model is fine). If you switch by mistake, restart Codex to return
to the configured model. A hard lock is tracked for a future update.

### Notebooks & agent SDKs (Coder AI Gateway)
The agent kernel (`Python (Agents)`) inherits `OPENAI_BASE_URL` and `OPENAI_API_KEY`, so
OpenAI-protocol clients route through the gateway with no extra config:

```python
# OpenAI protocol -> gateway -> Bedrock (OpenAI-compatible) provider
from langchain_openai import ChatOpenAI
llm = ChatOpenAI(model="openai.gpt-5.6-terra")
```

> **Bedrock SigV4 is not gateway-routable.** The AI Gateway only exposes OpenAI- and
> Anthropic-compatible endpoints, so `boto3` `bedrock-runtime`, `langchain-aws`
> `ChatBedrock`, and `llama-index-llms-bedrock` still call Amazon Bedrock **directly**
> via the workspace IAM role. Use the OpenAI clients above to route through the gateway.

### Developer environment
- **code-server** (VS Code in the browser)
- Web terminal
- Node.js 20 LTS, AWS CLI v2, AWS CDK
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
- **Image:** reuses the Claude Code workspace image
  ([`images/coder-workspace-claude-code/Dockerfile`](../../images/coder-workspace-claude-code/Dockerfile)),
  which already ships Node.js/npm/uv and the pre-warmed uv cache Codex + the MCP servers need.

## Parameters

| Parameter | Default | Options |
|-----------|---------|---------|
| Workspace size | 2 vCPU, 8 GiB | 2 vCPU/8 GiB, 4 vCPU/16 GiB, 8 vCPU/32 GiB |
| Home volume (GiB) | 30 | 10–500, can only grow |

## Notes
- Tools installed outside `/home/coder` are part of the container image; rebuild the image to
  add system packages. Files under `/home/coder` persist across restarts.
- For building and deploying AI agents to AWS, the [`awshp-k8s-challenge-agent`](../awshp-k8s-challenge-agent)
  template ships the agent frameworks + AWS deploy tooling.
