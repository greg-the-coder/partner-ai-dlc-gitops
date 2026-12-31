---
display_name: AI Agent Development
description: Build advanced AI agents and deploy them to AWS. EC2 Nitro sandbox workspace pre-loaded with agent frameworks (Strands, LangGraph, LangChain, LlamaIndex, Lyzr), AWS CDK/CLI, and Amazon Bedrock access.
icon: ../../../site/static/icon/k8s.png
maintainer_github: coder
verified: true
tags: [kubernetes, nitro-sandbox, ai, agents, agent-development, bedrock, python, coder-agents]
optimized_for: coder-agents
---

# AI Agent Development on AWS

> **Optimized for Coder Agents.** This is also the recommended template for running
> [Coder Agents](https://coder.com/docs): the agent frameworks and Amazon Bedrock
> tooling are pre-installed, so an agent — or a human builder — can start building on
> the first turn without setting up the environment.

A Coder workspace for **building advanced AI agents and deploying them to AWS**.
It runs in an **EC2 Nitro sandbox** with a persistent EBS home volume and comes with a
curated set of agentic-AI frameworks, AWS SDKs/tooling, and Amazon Bedrock access baked into
the image — everything you need to go from prototype to a deployable agent.

## Why this template

- **Batteries-included agent stack** — the major Python agent frameworks, AWS SDKs, and
  Bedrock integrations are installed system-wide, so you can build and iterate immediately.
- **Deploy to AWS** — AWS CLI v2 and AWS CDK are preinstalled to package and ship your
  agents (e.g. to Lambda, ECS/Fargate, or Amazon Bedrock AgentCore) from the workspace.
- **Bedrock-ready** — `boto3`, `langchain-aws`, and the LlamaIndex Bedrock integrations are
  preconfigured to call Amazon Bedrock models via the workspace IAM role.
- **Multi-framework** — build with Strands, LangGraph/LangChain, LlamaIndex, or Lyzr, and
  compare approaches in a single environment.
- **Persistent workspace** — work survives restarts on an encrypted EBS home volume.

## Capabilities

### Agent & AI frameworks (Python)
- **Strands Agents** (`strands-agents`, `strands-agents-tools`)
- **LangGraph** + **LangChain** (`langchain`, `langchain-aws`, `langchain-community`)
- **LlamaIndex** (`llama-index`, Bedrock LLM + embeddings, file readers)
- **Lyzr** (`lyzr-automata`)
- **Amazon Bedrock** via `boto3` / `botocore` / `langchain-aws`

### LLM routing via Coder AI Gateway
The workspace points the Python agent SDKs at the Coder AI Gateway so notebook LLM
calls are governed centrally. The agent kernel (`Python (Agents)`) inherits:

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
>
> Requires Coder v2.32+ with the **AI Governance Add-On** enabled on the deployment.

### Observability
- OpenTelemetry (`api`, `sdk`, OTLP exporter)
- Arize Phoenix (`arize-phoenix`)

### Document & web tooling
- Document parsing: `pypdf`, `python-docx`, `openpyxl`
- HTTP: `requests`, `httpx`, `pydantic`
- **Playwright** (headless Chromium) for web scraping / accessing workshop content

### Developer environment
- Python 3, Node.js 20 LTS, `uv` / `uvx`
- AWS CLI v2 and AWS CDK
- **code-server** (VS Code in the browser) and a web terminal
- Coder login module for one-step authentication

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
- **Image:** built from [`images/coder-workspace-challenge/Dockerfile`](../../images/coder-workspace-challenge/Dockerfile)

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
- Optimized for Coder Agents: this is also the recommended workspace when running
  Coder Agents against this deployment.
