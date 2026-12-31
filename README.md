# AWS Coder AI-DLC GitOps

AI-powered development platform on AWS: [Coder](https://coder.com) on Amazon EKS, with
workspaces across three compute lanes — **serverless Fargate**, **EC2 Spot**, and
**AWS Nitro Sandbox** (hardware-isolated) — and **Coder Agents** backed by Amazon Bedrock.

![Architecture Diagram](docs/images/AWSCoderSingleRegionv3-0.png)

## Overview

This repository deploys a complete AI-assisted development environment via a single
CloudFormation stack. Two capabilities are the focus of this platform:

- **Fargate workspaces** — developer workspaces run on AWS Fargate (serverless pods), with
  persistent home directories backed by Amazon EFS. No worker nodes to manage or scale for
  workspace compute.
- **EC2 Spot workspaces** — a second, standardized compute lane on an EKS Auto Mode **Spot
  NodePool** (auto-scaled, scales to zero when idle) for cost-optimized, larger, GPU, or
  privileged workloads. Home directories stay on Amazon EFS, so storage is identical across
  all lanes; the lane is chosen per workspace via the **Compute Lane** template parameter.
- **AWS Nitro Sandbox workspaces** — a third compute lane that runs each workspace Pod in
  its own **AWS Nitro Sandbox**: a hardware-isolated microVM with its own kernel, backed by
  the AWS Nitro System. It gives the strongest per-workspace isolation — a container escape
  or kernel exploit stays inside the Pod's own VM, not the node or neighboring Pods — with no
  application changes (same images, EFS home, and AWS identity). Runs on a dedicated on-demand
  EKS Auto Mode NodePool and requires Kubernetes 1.36+. Ideal for running untrusted or
  agent-generated code.
- **Coder Agents** — the built-in agentic coding assistant, wired to Amazon Bedrock (native)
  and its OpenAI-compatible endpoint (`bedrock-runtime/openai/v1`) so agents run entirely on
  AWS-hosted models.

See [Deployment](#deployment) to run it in your own AWS account.

## Why this matters: AWS AI-DLC

This platform is purpose-built to operationalize the **AWS AI-Driven Development Life Cycle
(AI-DLC)** — AWS's methodology for adopting agentic AI across the software lifecycle while
keeping humans in control. AI-DLC structures work into a **three-phase, human-approved
workflow** — *Inception* (the what and why), *Construction* (the how), and *Review* (did it
work) — where AI agents plan, implement, and review, and engineers make the decisions at
every phase gate. Agents pause and ask when they need clarification, and requirements stay
traceable down to the code they produce.

The hard part of adopting AI-DLC is not the agents — it is giving them a place to *act*
safely. That is what this repository provides:

- **A governed execution surface.** Agentic “Construction” means agents run commands,
  install dependencies, and execute generated code. Doing that on
  [Firecracker microVM](https://firecracker-microvm.github.io/)-isolated
  [Fargate workspaces](#fargate-workspaces) confines each agent run to a disposable,
  single-tenant VM — the blast radius of an autonomous action is one sandbox. For the
  highest-risk, untrusted, or fully-autonomous runs, the
  [**AWS Nitro Sandbox** lane](#workspace-compute-lanes-fargate-ec2-spot-aws-nitro-sandbox)
  tightens that boundary further: each Pod runs on the **AWS Nitro System** with a
  hardware-enforced trust boundary, per-Pod policy enforcement from inside the guest, and an
  optional confidential mode (encrypted memory + cryptographic attestation) — isolation that
  holds even against a compromised node or cluster administrator, which Fargate's managed
  data plane does not offer.
- **Enterprise guardrails by construction.** Workspaces inherit scoped IAM roles, run inside
  your VPC, use models served through Amazon Bedrock, and are provisioned from version-
  controlled, reviewable templates. Access, networking, models, and tooling are all things
  the enterprise defines — not the agent.
- **Centralized, auditable AI access.** [Coder Agents](#coder-agents) route through
  admin-configured Bedrock providers and models, so model choice, usage, and budgets are
  governed centrally rather than per-developer.

### Fit for highly regulated enterprises — and everyone else

For **highly regulated industries** (financial services, healthcare, public sector), the
primary barrier to agentic AI is not capability but **control, isolation, and
auditability**. Running AI-DLC on this platform addresses those directly: VM-level isolation
per workspace (Firecracker on Fargate) with no shared kernels — and, for workloads that
demand the strongest boundary, an optional **AWS Nitro Sandbox** lane that adds a
hardware-enforced trust boundary, per-Pod policy enforcement, and a confidential mode
(encrypted memory + attestation) that protects the workload even from node and cluster
administrators. Data and inference stay within AWS accounts
and Regions you control, IAM/VPC boundaries wrap every agent, and human approval gates are
built into the methodology. AWS's own [Responsible AI
Policy](https://aws.amazon.com/ai/responsible-ai/policy/) — review agent output and costs —
maps cleanly onto AI-DLC's human-in-the-loop phase gates.

The same properties let **any size enterprise** scale agentic development effectively:
start small with disposable sandboxes, keep humans deciding intent and reviewing output, and
grow agent autonomy as confidence in the guardrails grows — without standing up bespoke
isolation or governance infrastructure.

**Learn more about AI-DLC:**

- AWS DevOps Blog — [AI-Driven Development Life
  Cycle](https://aws.amazon.com/blogs/devops/ai-driven-development-life-cycle/) (methodology)
- `awslabs/aidlc-workflows` — [adaptive AI-DLC workflow rules for AI coding
  agents](https://github.com/awslabs/aidlc-workflows) (Kiro, Amazon Q, Claude Code, Cursor,
  Copilot, and more)
- `aws-samples/sample-collaborative-ai-dlc` — [collaborative AI-DLC
  platform](https://github.com/aws-samples/sample-collaborative-ai-dlc) (reference
  implementation)

## Fargate Workspaces

Workspaces are scheduled onto an EKS **Fargate profile** (`coder-workspaces`, selector
`namespace=coder-ws`) instead of EC2 worker nodes. Because Fargate does not support EBS
volumes, persistent storage uses **Amazon EFS** mounted `ReadWriteMany`.

### Firecracker microVM isolation — sandboxes for humans *and* agents

AWS Fargate runs every pod inside a dedicated
[**Firecracker microVM**](https://firecracker-microvm.github.io/). Each workspace therefore
gets hardware-virtualized, single-tenant isolation — its own kernel and a minimal,
purpose-built virtualization boundary — rather than sharing a kernel with neighboring
containers, while still booting in a fraction of a second.

That combination of **strong isolation + fast, ephemeral startup** is exactly what you want
for **cloud sandboxes used by both human developers and agentic AI**:

- **Blast-radius containment** — an autonomous agent running commands, installing packages,
  or executing generated code is confined to a single-use microVM, not a shared host.
- **Clean, reproducible environments** — workspaces are disposable; spin one up per
  developer, per task, or per agent run and throw it away.
- **Defense in depth** — VM-level isolation layers on top of Kubernetes namespaces, IAM
  scoping, and VPC network controls.

This makes the platform a safe execution surface for letting AI agents *build* — not just
suggest — inside guardrails the enterprise controls.

| Component | Purpose |
|-----------|---------|
| EKS Fargate profile `coder-workspaces` | Runs workspace pods labelled `compute=fargate` in the `coder-ws` namespace serverlessly |
| Dedicated Fargate subnets (2 AZs) | Private subnets for Fargate pod ENIs |
| EFS file system (encrypted, elastic throughput) | Persistent `/home/coder` per workspace, survives restarts |
| EFS mount targets + NFS security group | Reachable from Fargate pods over port 2049 within the VPC |
| `efs-static` StorageClass (`efs.csi.aws.com`) | Binds each workspace PVC to its EFS access point |
| `FargatePodExecutionRole` | Pulls images and runs pods under `AmazonEKSFargatePodExecutionRolePolicy` |

Workspace templates create an EFS access point + PV/PVC per workspace and mount it at
`/home/coder`. Tools installed outside the home directory live in the container image.

### Stronger isolation when you need it: the AWS Nitro Sandbox lane

Fargate's Firecracker isolation is the right default for most human and agent workspaces.
For untrusted or fully-autonomous agent runs, or regulated workloads, the **`nitro`**
[compute lane](#workspace-compute-lanes-fargate-ec2-spot-aws-nitro-sandbox) runs each Pod in
its own **AWS Nitro Sandbox**, adding a hardware-enforced trust boundary, per-Pod policy, and
an optional confidential (encrypted-memory) mode on top of per-Pod microVM isolation — same
images, EFS home, and AWS identity, as a one-line RuntimeClass opt-in. See
[Choosing a lane](#choosing-a-lane) for the full comparison.

## Workspace compute lanes (Fargate, EC2 Spot, AWS Nitro Sandbox)

Every template exposes a **Compute Lane** parameter. All lanes keep an identical,
per-workspace **EFS-backed `/home/coder`** (`efs-static`, `ReadWriteMany`) — including Nitro,
where the EFS CSI driver performs the NFS mount inside the sandbox — so only isolation, cost,
and scheduling differ.

| Lane | Isolation | Ops & cost | Requirements | Best for |
|------|-----------|------------|--------------|----------|
| **`fargate`** (default) | Per-Pod Firecracker microVM (own kernel), AWS-managed data plane | Serverless, pay-per-Pod, nothing to scale | none extra | Most human + agent workspaces — the simplest strong default |
| **`spot`** | Standard node runtime (shared kernel) on EC2 Spot | Auto-scaled, scales to zero, lowest cost; nodes can be reclaimed | EKS Auto Mode | Cost-sensitive, larger/GPU/privileged, interruption-tolerant work |
| **`nitro`** | Per-Pod **AWS Nitro Sandbox** microVM **+ hardware trust boundary**, attestation, per-Pod Cedar policy, optional confidential (encrypted-memory) mode | On-demand EC2 (higher cost, no scale-to-zero); CPU/memory fixed at boot; +256 MiB overhead | EKS Auto Mode on **K8s 1.36+**, `aws-efs-csi-driver` ≥ 3.5.0 | Untrusted / fully-autonomous agent code; regulated workloads; need attestation, confidential mode, or your own node-level controls |

**Scheduling:** `fargate` Pods carry the label `compute=fargate` and are matched by the EKS
Fargate profile. `spot` and `nitro` Pods use `nodeSelector` + toleration
`coder.workspace/lane=<lane>` to land on their Karpenter `NodePool`
(`infrastructure/k8s/{spot,nitro}-nodepool.yaml`); the `nitro` Pod also sets
`runtimeClassName: isolated-sandbox`. Both NodePools plug into **EKS Auto Mode** (built-in
`default` NodeClass), auto-scale on demand, and are tainted so only opted-in workspaces land
there.

### Choosing a lane

Fargate and Nitro both run each workspace in its **own microVM kernel**; the difference is the
trust boundary and control model. Spot trades isolation strength for cost.

- **Pick `fargate` (default)** for most human and agent workspaces — serverless simplicity
  with strong per-Pod isolation and nothing to operate.
- **Pick `nitro`** when you need a *hardware-enforced* boundary: untrusted or fully-autonomous
  agent code, regulated workloads, or when you need **attestation**, **confidential mode**
  (protects data even from node/cluster admins), or agent nodes behind **your own** network
  controls. Trade-offs: on-demand EC2 cost, Kubernetes 1.36+, and size fixed at boot.
- **Pick `spot`** for cost-optimized, larger, GPU, or privileged/Docker workloads where Spot
  interruption is acceptable (standard node runtime; add other controls if isolation matters).

The Nitro lane adds *kernel* isolation only — network reachability still uses the deployment's
existing ingress/egress controls.

## Coder Agents

Coder Agents are configured during deployment via the `coderd` Terraform provider (no
console clicks required). Two AI providers are provisioned:

| Provider (name) | Type | Endpoint | Models |
|----------|------|----------|--------|
| `bedrock` ("AWS Bedrock") | Bedrock (native, Pod Identity IAM) | `bedrock-runtime.us-east-1` | Claude Opus 4.6 (default), Claude Haiku 4.5 (small/fast) |
| `openai-compat` ("OpenAI-compatible (AWS Bedrock)") | OpenAI-compatible (Bedrock native OpenAI endpoint) | `bedrock-runtime.us-east-1/openai/v1` | OpenAI GPT-5.6 Sol, xAI Grok 4.6 |

Notes:
- Anthropic, OpenAI, and xAI models use cross-region inference profile IDs (`global.`/`us.`)
  and are served from **us-east-1**, independent of the stack's deployment region.
- Native Bedrock credentials come from the workspace/`coderd` pod IAM role (EKS Pod
  Identity), so no static access keys are stored for the `bedrock` provider.
- The OpenAI-compatible provider authenticates with an **Amazon Bedrock API key** (a
  `bedrock.amazonaws.com` IAM service-specific credential) generated automatically and
  stored in Secrets Manager.
- Provider and model configuration is applied declaratively by the
  [`ai-providers/`](./ai-providers) Terraform (the `coderd` provider) during the CodeBuild
  deploy step, replacing the earlier direct `/api/v2/ai/providers` and
  `/api/experimental/chats/model-configs` API calls.

## Workspace Templates

Templates live in [`templates/`](./templates) and are pushed by the deployment job with the
Coder Terraform provider (see [GitOps Workflow](#gitops-workflow)). Each template's `description` and
`README.md` describe its capabilities so Coder Agents can pick the right environment.

| Template | Display Name | Best for |
|----------|--------------|----------|
| `awshp-k8s-challenge-agent` | AI Agent Development | Build AI agents for AWS (Strands, LangGraph, LangChain, LlamaIndex, Bedrock AgentCore) in Jupyter and code-server. The only template Coder Agents can use. |
| `awshp-k8s-base-claudecode` | Claude Code | Claude Code through the Coder AI Gateway (Claude on Amazon Bedrock). |
| `awshp-k8s-base-codex` | OpenAI Codex | OpenAI Codex CLI through the Coder AI Gateway (OpenAI models on Amazon Bedrock). |
| `awshp-k8s-base-kirocli` | Kiro CLI | Kiro CLI and the Kiro IDE link. |

All four share [`templates/modules/aidlc-workspace`](./templates/modules/aidlc-workspace): each
workspace is a Deployment in its own EC2 Nitro sandbox (`isolated-sandbox` RuntimeClass, `nitro-sandbox`
node pool) with an encrypted EBS home volume (`coder-ws-gp3`, resizable), code-server, and a
**CPU** parameter of 2, 4 or 8 vCPUs (4 GiB of memory per vCPU). Each template has a **Standard**
preset with `PrebuildsPerTemplate` prebuilt workspaces, so a new workspace is usually claimed
rather than built (code-server starts at the claim, so it runs with the user's environment).

The **Claude Code**, **Codex**, and **Kiro CLI** templates connect to the
[Agent Toolkit for AWS](https://aws.amazon.com/products/developer-tools/agent-toolkit-for-aws/)
**AWS MCP Server** — one managed, remote endpoint giving each assistant AWS API
access (`call_aws`), live AWS documentation/API-reference search,
runtime-discoverable skills, and a sandboxed Python tool. In the workspaces the
server is reached over stdio via `uvx mcp-proxy-for-aws` (SigV4), signed with
the workspace's EKS Pod Identity credentials. This replaces the former per-assistant set of
[AWS Labs MCP servers](https://github.com/awslabs/mcp) (IaC, pricing,
Serverless, CloudWatch), which AWS now supersedes with the Agent Toolkit.

> The org-level **Coder Agents** assistant connects to the AWS MCP Server via the
> Coder AI Governance MCP registration (`ai-providers/ai_providers.tf`) using
> **anonymous** auth (`auth_type = none`) — AWS documentation search and agent
> skills. Per-user OAuth 2.1 (AWS Sign-in) is **not** usable for a server-side
> Coder MCP server: AWS Sign-in's Dynamic Client Registration only accepts
> allow-listed redirect URIs (localhost + specific SaaS vendors), so Coder's
> callback is rejected. Full AWS **API** access lives in the workspaces,
> where `mcp-proxy-for-aws` signs requests with the workspace's Pod Identity credentials (SigV4).
> See `agent-toolkit/README.md`.

## Prerequisites

- An AWS account with permissions to create VPC, EKS, Aurora, CloudFront, ECR, CodeBuild, IAM, Lambda, KMS, S3, SSM and Secrets Manager resources (`CAPABILITY_NAMED_IAM`).
- Region `us-east-1`, `us-east-2` or `us-west-2`.
- Per environment: 1 VPC, 2 Elastic IPs and 1 NAT gateway in the Region. Default quotas (5 VPCs, 5 EIPs) leave room for two environments per Region if the account has nothing else.
- A Coder Premium license (optional: without one, coderd runs a single replica with Community Edition features).

## Deployment

One CloudFormation stack per environment, [`infrastructure/aidlc-platform.yaml`](./infrastructure/aidlc-platform.yaml). Stack create, update and delete run unattended: a CodeBuild job checks out this repository at `RepositoryCommit` and runs [`deploy/coder-deploy.sh`](./deploy/coder-deploy.sh), and a second CodeBuild project builds the workspace images from [`images/`](./images) in parallel with the cluster.

| What | How |
| --- | --- |
| Network | VPC `10.<EnvironmentIndex>.0.0/16`, two private subnets, one regional NAT gateway (fixed outbound IPs, `NatGatewayPublicIps` output), no public subnets |
| Cluster | EKS Auto Mode `aidlc-<EnvironmentName>` owned by CloudFormation (access entries, Pod Identity, control plane logs) |
| Database | Aurora PostgreSQL 17 Serverless v2, IAM authentication, optional reader in the second zone, final snapshot on delete |
| Coder | Helm chart `CoderVersion` (default 2.40.4), `ControlPlaneReplicas` replicas across both zones with a license, first admin created by the job, license applied from Secrets Manager |
| Access | CloudFront → VPC origin → internal NLB (restricted to CloudFront's origin-facing ranges). Optional `CustomDomain` (and `*.CustomDomain` for subdomain apps) with an ACM certificate in us-east-1 (`CustomDomainCertificateArn`); `CustomDomainHostedZoneId` creates the Route 53 records, otherwise create the `CustomDomainDnsRecords` output yourself |
| Images | ECR `aidlc-<EnvironmentName>/coder-workspace-*`, tagged with `RepositoryCommit` |
| Workspaces | Namespace `coder-ws`, each workspace in an EC2 Nitro sandbox (`runtimeClassName: isolated-sandbox`, enforced) on the `nitro-sandbox` node pool (m7a/m6a, capped at `WorkspaceMaxVcpus`); home volumes on the default `coder-ws-gp3` StorageClass (encrypted EBS) |
| Provisioners | With a license, `ProvisionerReplicas` external provisioners (`coder-provisioner` chart) build workspaces; coderd runs none |
| Templates | With a license, the job pushes the four [workspace templates](#workspace-templates) as the `aidlc-gitops` service account, a new active version per `RepositoryCommit`; every user can use them |
| Prebuilds | `PrebuildsPerTemplate` (default 1) per template; `PrebuildSchedule` `business-hours` (07:00–19:00 Monday–Friday in `PrebuildTimezone`, none otherwise) or `always` |
| Quota | `WorkspaceQuotaPerUser` (default 16) vCPUs of workspaces per user, through the Everyone group; prebuilt workspaces get an extra allowance on the `coderprebuiltworkspaces` group (16 vCPUs per template per prebuild) |
| Egress | Workspaces reach the internet but not the VPC, Service range or instance metadata. The `coder.com/egress=allowlist` label (Anthropic, GitHub and the Coder URL only) is not enforced inside Nitro sandboxes yet ([Phase 2 results](./spikes/phase2/RESULTS.md)) |
| Workspace AWS access | `WorkspaceAwsAccess`: `none`, `bedrock` (Bedrock models plus read-only AWS) or `workshop` (adds lab services and `aidlc-<EnvironmentName>-lab-*` roles under a permissions boundary) |
| Workshop role | `aidlc-workshop-<EnvironmentName>` for attendees' console and `kubectl` (read-only, no secrets), assumable by `WorkshopRoleTrustedPrincipalArns` |

The template is larger than 51,200 bytes, so deploy it from S3:

```bash
aws cloudformation deploy \
  --region us-east-2 \
  --stack-name aidlc-prod \
  --template-file infrastructure/aidlc-platform.yaml \
  --s3-bucket <staging bucket in the same Region> \
  --capabilities CAPABILITY_NAMED_IAM \
  --parameter-overrides \
    EnvironmentName=prod EnvironmentIndex=40 \
    CoderAdminEmail=admin@example.com \
    RepositoryCommit=$(git rev-parse HEAD) \
    CoderLicense="$(cat license.jwt)"
```

`RepositoryCommit` must be pushed to `RepositoryUrl`. The deployment job runs in `<DeployImageRepository>:<CoderVersion>` (default `public.ecr.aws/v1u7c9b4/coder-codebuild`); for a private copy in this account's ECR, set `DeployImagePullCredentials=SERVICE_ROLE`.

Creating a stack takes about 30 minutes. Progress is in the CloudFormation **Events** tab and the `/aidlc/<EnvironmentName>/deploy` log group.

### Updates

Update the stack with new parameter values:

- `CoderVersion`: patch releases roll replica by replica; a minor upgrade snapshots Aurora, stops coderd, runs the migrations and starts again (a few minutes of downtime). Downgrades are refused.
- `KubernetesVersion`: CloudFormation upgrades the cluster one minor version at a time.
- `RepositoryCommit`: rebuilds the images, re-runs the deployment job from that commit and pushes new template versions.

### Access

Stack outputs: `CoderURL`, `CoderAdminUsername` and `CoderAdminPasswordSecretArn` (the first admin's password in Secrets Manager). For `kubectl`, set `ClusterAdminPrincipalArn` and run the `KubeconfigCommand` output.

## GitOps Workflow

The deployment job applies [`templates/main.tf`](./templates/main.tf) (Coder `coderd`
Terraform provider, state in the stack's Terraform state bucket) after copying the shared
module into each template with [`templates/vendor-module.sh`](./templates/vendor-module.sh).
Template versions are named after `RepositoryCommit` and use that commit's images. To
change a template, commit to the repository and update the stack's `RepositoryCommit`;
edits made in the Coder UI are replaced by the next deployment.

To check a template locally:

```bash
cd templates
./vendor-module.sh
terraform -chdir=awshp-k8s-with-claude-code init -backend=false
terraform -chdir=awshp-k8s-with-claude-code validate
```

## Architecture Summary

- **EKS** — Auto Mode (control plane + system workloads) with three workspace compute lanes: a dedicated **Fargate profile** (`compute=fargate` pods), an auto-scaled **EC2 Spot NodePool** `coder-ws-spot` (`compute=spot` pods), and an on-demand **AWS Nitro Sandbox NodePool** `coder-ws-nitro` (`compute=nitro` pods, `isolated-sandbox` RuntimeClass for per-Pod hardware isolation)
- **Aurora PostgreSQL Serverless v2** — Coder database (encrypted, KMS).
  `coderd` authenticates with **RDS IAM database authentication** (`CODER_PG_AUTH=awsiamrds`):
  it mints a short-lived RDS auth token via EKS Pod Identity for every DB connection, so
  `coder-db-url` is passwordless and **no DB password is stored anywhere**. The RDS-managed
  master credential (`ManageMasterUserPassword`, KMS-encrypted in Secrets Manager) is used
  only at deploy time to bootstrap the passwordless `coder_iam` role (`GRANT rds_iam`) via an
  in-cluster psql Job. Uses
  `DeletionPolicy: Retain` so a stack rollback/delete never destroys the database
  (re-attach or clean up the retained cluster when reusing the same `EKSClusterName`).
- **CloudFront + Network Load Balancer** — secure global access to Coder
- **VPC** — public/private/Fargate subnets across 2 AZs, NAT gateways for egress
- **EFS** — persistent workspace home directories (Fargate-compatible). Uses
  `DeletionPolicy: Retain` so a stack rollback/delete never destroys home dirs.
  A restrictive **filesystem policy** (`FileSystemPolicy`) requires every mount
  to go through an EFS **access point** and denies direct filesystem-root and
  `ClientRootAccess` mounts, so a workspace cannot bypass its own access point to
  reach the shared root (see [EFS access isolation](#efs-access-isolation)).
- **ECR** — `aidlc-<EnvironmentName>/coder-workspace-*` repositories holding the workspace images built by the stack's image build
- **Secrets Manager** — admin password, session token, Amazon Bedrock API key
- **IAM** — `<cluster>-workshop-user` workspace role (Bedrock, S3, Secrets Manager, EKS, EFS, etc.), where `<cluster>` is `EKSClusterName` so multiple environments can coexist in one account

### EFS access isolation

One shared EFS filesystem (`<cluster>-workspace-homes`) stores every workspace
home directory. Each workspace gets its own **access point** rooted at
`/workspaces/<workspace-id>`, mounted at `/home/coder`, and its persistent
volume uses the CSI handle `<file-system-id>::<access-point-id>` — never a
filesystem-only handle, which would request the shared root (see
[coder/registry#1333](https://github.com/coder/registry/pull/1333)).

The filesystem's `FileSystemPolicy` enforces this at the filesystem level:

- `ClientMount`/`ClientWrite` are allowed **only** through a mount target and
  **only** when an EFS access-point ARN is presented.
- Mounts that present no access point (a direct filesystem-root mount) are
  denied.
- `ClientRootAccess` (NFS uid/gid 0) is always denied.

**Validated behavior:** a normal access-point workspace stays healthy; a
workspace whose volume requests the filesystem root never obtains a usable home
directory (its agent stays `connecting`).

**Prerequisites** this stack already satisfies: a mount target in each Fargate
AZ, and a mount-target security group allowing NFS/TCP 2049 from the workspace
pods (here, the VPC CIDR).

**Known limitation:** the policy enforces that *an* access point is used, but
does not cryptographically bind a specific access point to a specific workspace.
A user who learns another workspace's access-point ID and can reach a mount
target could attempt to mount it. For stronger isolation use one or more of:
separate filesystems per team/tenant/trust boundary, security groups for Pods,
tightly scoped Kubernetes permissions (so users cannot create/modify arbitrary
PVs/PVCs/Pods), and restricted AWS permissions (do not grant
`elasticfilesystem:DescribeAccessPoints` to workspaces unless required).

**Cleanup caution:** because root mounts are blocked, deleted workspace
directories cannot be reclaimed by mounting the filesystem root. Use a
narrowly scoped administrative access point rooted at `/workspaces` and remove
only the intended directory — never a general-purpose access point rooted at
`/`. Applying the policy changes mount behavior for every workspace on the
filesystem; validate on a dedicated test filesystem first when possible.

## Troubleshooting

| Symptom | Checks |
|---------|--------|
| Stack creation fails | `/aidlc/<EnvironmentName>/deploy` and `/aidlc/<EnvironmentName>/image-build` log groups; VPC and EIP quotas |
| Cannot reach `CoderURL` | CloudFront status is `Deployed`; NLB target health; `kubectl get pods -n coder` |
| Workspace won't start | Workspace build log in Coder; `kubectl get pods,pvc -n coder-ws`; `kubectl get nodeclaims` (the `nitro-sandbox` pool launches a node in about 5 minutes); `WorkspaceMaxVcpus` and the user's quota |
| Workspace image pull error / `ImagePullBackOff` | The `/aidlc/<EnvironmentName>/image-build` build for `RepositoryCommit` succeeded; ECR `aidlc-<EnvironmentName>/coder-workspace-*` has that tag |
| Coder Agent model errors | Bedrock model access in us-east-1; provider config via `/api/v2/ai/providers`; Amazon Bedrock API key secret populated |

## Cleanup

Delete the stack. The teardown job removes the load balancer, workspace volumes, CloudFront VPC origin and Terraform state; CloudFormation deletes everything else. It keeps a final Aurora snapshot (`aidlc-<EnvironmentName>-aurora` snapshot) and the CloudFront access log bucket (objects expire after 90 days).

## Resources

- [AWS AI-DLC (AI-Driven Development Life Cycle)](https://aws.amazon.com/blogs/devops/ai-driven-development-life-cycle/) and [awslabs/aidlc-workflows](https://github.com/awslabs/aidlc-workflows)
- [Firecracker microVM](https://firecracker-microvm.github.io/) (powers AWS Fargate isolation)
- [AWS Nitro Sandboxes on Amazon EKS](https://docs.aws.amazon.com/eks/latest/userguide/sandboxing.html) (hardware-isolated / confidential pods — the `nitro` lane)
- [Coder Documentation](https://coder.com/docs)
- [Amazon EKS Fargate](https://docs.aws.amazon.com/eks/latest/userguide/fargate.html)
- [Amazon EFS CSI Driver](https://docs.aws.amazon.com/eks/latest/userguide/efs-csi.html)
- [AWS Responsible AI Policy](https://aws.amazon.com/ai/responsible-ai/policy/)

## License

See [LICENSE](LICENSE).

## Contributing

Designed for AWS AI Builder Lab events. Follow standard GitOps practices and test changes in
a non-production environment first.
