# Phase 3 test results

Account `227462955655`, Region `us-east-2`, 2026-12-31. Stack `aidlc-p1` from [`infrastructure/aidlc-platform.yaml`](../../infrastructure/aidlc-platform.yaml) (`EnvironmentName=p1`, `EnvironmentIndex=41`, Premium license, `WorkspaceAwsAccess=workshop`, defaults otherwise: `PrebuildsPerTemplate=1`, `PrebuildSchedule=business-hours`, `WorkspaceQuotaPerUser=16`, no custom domain), public deploy image `coder-codebuild:2.40.4`.

## Bugs found and fixed during the test

| Commit | Problem | Fix |
| --- | --- | --- |
| `e380d03` | `coderd_template` rejects descriptions over 127 characters at plan time (`terraform validate` doesn't check it); the first two creates failed in `sync_templates`. | Shorter descriptions, with a comment on the limit. |
| `e380d03` | Templates were pushed before CloudFront was connected, so prebuild agents couldn't reach the access URL until the job finished. | `sync_templates` now runs after `connect_cloudfront`, `check_health` and `wait_image_build`. |
| `a68e74c` | A claimed prebuild keeps its processes. code-server, started during the prebuild, kept the `prebuilds` user's environment (`CODER_WORKSPACE_OWNER_NAME=prebuilds`, that user's AI Gateway token) in every code-server terminal. | code-server and the Kiro Jupyter poller have `count = 0` while `data.coder_workspace.me.is_prebuild`; the claim build adds them. |
| `36e12a4` | Prebuilds are owned by the `prebuilds` system user, whose only allowance was the Everyone group's. With `PrebuildsPerTemplate=2` (8 prebuilds, 26 vCPUs) the challenge template's prebuilds failed with `insufficient quota`. | The job sets the `coderprebuiltworkspaces` group's allowance (coderd creates it, at 0) to `PrebuildsPerTemplate x 4 templates x 8 vCPUs x 2`. |

## Results (final run, `a68e74c` then `36e12a4`)

| Test | Result | Evidence |
| --- | --- | --- |
| Create | Pass | 31 min unattended (20:43-21:14). Job order: ... egress check, CloudFront, health, images, service account `aidlc-gitops` and token, Everyone quota 16, templates. |
| GitOps service account | Pass | `aidlc-gitops`: `is_service_account=true`, `login_type=none`, roles `template-admin`, `user-admin`. Token in secret `coder/coder-gitops-token`; a re-run validates it (`Using the aidlc-gitops API token`) instead of creating another. It can `PATCH` both the Everyone and `coderprebuiltworkspaces` groups. |
| Templates | Pass | 4 templates, each with one active version named by Coder and message `Commit <sha12>`, job `succeeded`. `agents_allowed` only on `awshp-k8s-challenge-agent`; `default_ttl_ms` 8 h; ACL: Everyone `use`, no users. Terraform state `coder/templates.tfstate` in the stack's state bucket. |
| Prebuilds | Pass | One per template within 30 s of the push, agents `ready` 1-5 min later (node launch and image pull). No code-server app until claimed. |
| Claim | Pass | Standard preset, Deployment-based workspace: agent connected 5-7 s, `ready` in 9 s before the code-server change and 31-32 s after it (code-server downloads and starts at the claim). The pod is not replaced (same UID); the home PVC is kept. code-server runs as the new owner (`CODER_WORKSPACE_OWNER_NAME=admin`, its `OPENAI_BASE_URL`/`ANTHROPIC_BASE_URL`). The S5 `kubernetes_pod` fallback wasn't needed. |
| Non-prebuilt create | Pass | 8 vCPU challenge workspace (no preset): `ready` in 2 min 56 s, including a new m6a.4xlarge node. |
| Stop / start | Pass | Stop 9 s (Deployment removed, PVC kept); start 31 s; a file in `/home/coder` survived. |
| Quota | Pass | Workspaces cost their vCPUs: 2 claims (4 + 4) and the 8 vCPU workspace used 16 of 16; a further 2 vCPU workspace failed with `insufficient quota`. Prebuilds don't count against the claiming user until claimed. |
| Update: `PrebuildsPerTemplate` 1 -> 2, `WorkspaceQuotaPerUser` 16 -> 24 | Pass (after `36e12a4`) | 3.8 min, Everyone allowance 24, new template versions, 7 of 8 prebuilds (the 8th hit the quota bug above). **75 probes of `/api/v2/buildinfo` through CloudFront every ~4 s: 0 failures.** |
| Update: `RepositoryCommit` -> `36e12a4` | Pass | 7.3 min (image rebuild included). `coderprebuiltworkspaces` allowance 128; all 8 prebuilds replaced with the new versions and `ready` within 5 min. The 3 failed prebuilds of the previous version stayed `failed` (no resources) until the stack was deleted. |
| Codex | Pass | `codex-cli 0.159.2` in the claimed workspace; the startup config validation passed. |
| Delete | Pass | 20.5 min with 8 prebuilds and a claimed workspace running. Left only the Aurora final snapshot and the CloudFront log bucket (by design; removed for the test). No workspace EBS volume, VPC, EIP, NLB, VPC origin, distribution, ECR repository, IAM role, log group, SSM parameter or secret left. |

## Notes

- AI Gateway calls from Claude Code and Codex aren't tested: the providers they route to (`bedrock-claude-sonnet`, `bedrock-mantle`) are created in Phase 4a.
- Recovering a create that failed with `--disable-rollback` doesn't work: the `DeployWaitHandle` keeps the failed signal, so the recreated `DeployWaitCondition` fails at once even when the job succeeds. Delete and recreate the stack instead (normal creates roll back).
- The 4 vCPU / 16 GiB size doesn't fit an m6a/m7a.xlarge with the sandbox overhead; Auto Mode used 2xlarge and 4xlarge nodes.
- The custom domain parameters (`CustomDomain`, `CustomDomainCertificateArn`, `CustomDomainHostedZoneId`) passed cfn-lint but weren't deployed: no domain or certificate was available.
