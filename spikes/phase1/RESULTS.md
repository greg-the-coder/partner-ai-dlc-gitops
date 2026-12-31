# Phase 1 test results

Account `227462955655`, Region `us-east-2`, 2026-12-31. Stack `aidlc-p1` from [`infrastructure/aidlc-platform.yaml`](../../infrastructure/aidlc-platform.yaml) (`EnvironmentName=p1`, `EnvironmentIndex=41`, Premium license, `ControlPlaneReplicas=2`). The deployment image is a private build of the CE Dockerfile ([`deploy-image.yaml`](deploy-image.yaml)), because `public.ecr.aws/v1u7c9b4/coder-codebuild` has no 2.40.x tags yet. [`verify.sh`](verify.sh) checks an environment through CloudFront.

| Test | Commit | Result | Evidence |
| --- | --- | --- | --- |
| Create (2.40.4) | `5b54aad` | Fail, fixed | `CreateVpcOrigin` AccessDenied: CloudFront checks the caller's `ec2:DescribeInternetGateways` (CE's `ec2:*` hid this). Deploy role now has read-only `ec2:Describe*` and `elasticloadbalancing:Describe*` (`bbe4c6b`). The rollback ran the teardown and left only the retained items (Aurora final snapshot, CloudFront log bucket). |
| Create (2.40.3) | `bbe4c6b` | Pass | 30 min unattended. Image build (4 images) 6.5 min, in parallel with the cluster. Coder 2.40.3 through CloudFront; license applied, `high_availability` and `workspace_prebuilds` entitled, no entitlement errors; 2 replicas meshed, one per zone on `m6a.xlarge` `coder-control-plane` nodes; PDB allows 1 disruption; NLB internal, source ranges = CloudFront origin-facing list; SSM parameters under `/aidlc/p1/`. |
| Update: `CoderVersion` 2.40.3 -> 2.40.4 and `RepositoryCommit` -> `a2bee1b` | `a2bee1b` | Pass | 8.5 min unattended. Job logged "Patch upgrade 2.40.3 -> 2.40.4 (rolling)", skipped admin creation, found the license already applied, rebuilt the images for the new commit and waited for them. Polling `/api/v2/buildinfo` through CloudFront every 5 s: 100 probes, 1 timeout (5 s) at the version switch. |
| Delete | `a2bee1b` | Pass | Unattended. Left only the Aurora final snapshot and the CloudFront log bucket (both by design). No VPC, EIP, NLB, VPC origin, distribution, cluster, volume, ECR repository, IAM role, log group, SSM parameter or Terraform state left. |

Also checked locally: `prepare_upgrade` branches with stubbed `helm`/`kubectl`/`aws` (fresh install, same version, patch, minor with snapshot and scale to zero, downgrade refused). Not yet run on AWS: a minor upgrade, and a `CoderLicense` change on update (the trigger now keys on the JWT signature).
