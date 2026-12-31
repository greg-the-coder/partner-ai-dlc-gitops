#!/bin/bash
# ---------------------------------------------------------------------------
# Deploy, upgrade or tear down Coder Premium in one AI-DLC demo environment.
#
# Run by the CodeBuild project in infrastructure/aidlc-platform.yaml, which
# checks out this repository at the stack's RepositoryCommit and supplies the
# environment below. Both actions are idempotent and safe to re-run.
#
#   coder-deploy.sh deploy     Prepare the namespaces and the control-plane
#                              node pool, bootstrap the database role,
#                              install or upgrade Coder with Helm, create the
#                              first admin, apply the license, point
#                              CloudFront at the internal NLB through a VPC
#                              origin, wait for the workspace image build,
#                              and answer CloudFormation.
#   coder-deploy.sh teardown   Remove what Kubernetes created outside
#                              CloudFormation (load balancer, volumes), the
#                              CloudFront VPC origin and the Terraform state,
#                              and answer the stack's Delete request.
#                              CloudFormation then deletes the cluster.
#
# Environment (set by the CodeBuild project):
#   STACK_NAME, ENVIRONMENT_NAME, EKS_CLUSTER_NAME, CODER_VERSION,
#   CODER_REPLICAS, VPC_ID, VPC_CIDR, PRIVATE_SUBNET_{1,2}, DB_CLUSTER_ID,
#   DB_HOST, DB_PORT, DB_NAME, DB_MASTER_USERNAME*, DB_MASTER_PASSWORD*,
#   CODER_ADMIN_EMAIL, CODER_ADMIN_USERNAME, CODER_ADMIN_PASSWORD*,
#   CODER_LICENSE* (optional), CLOUDFRONT_DISTRIBUTION_ID, CLOUDFRONT_DOMAIN,
#   TF_STATE_BUCKET, REPOSITORY_COMMIT
#   (* injected from Secrets Manager)
# Set by the trigger function per request:
#   IMAGE_BUILD_ID, and WAIT_HANDLE_URL (stack create) or CFN_RESPONSE_URL,
#   CFN_STACK_ID, CFN_REQUEST_ID, CFN_LOGICAL_RESOURCE_ID,
#   CFN_PHYSICAL_RESOURCE_ID (stack update and delete)
# ---------------------------------------------------------------------------
set -euo pipefail

ACTION="${1:-${AIDLC_ACTION:-}}"
REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"
CLUSTER="${EKS_CLUSTER_NAME:-}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# coderd (service account "coder") runs in NAMESPACE; workspaces run in
# WORKSPACE_NAMESPACE as WORKSPACE_SERVICE_ACCOUNT. Both service accounts
# have EKS Pod Identity associations in the stack.
NAMESPACE="coder"
WORKSPACE_NAMESPACE="coder-ws"
WORKSPACE_SERVICE_ACCOUNT="coder-ws"
CONTROL_PLANE_NODE_POOL="coder-control-plane"
NODE_POOL_TAINT_KEY="coder.com/node-pool"
RELEASE="coder"
DB_IAM_USER="coder_iam"
SSM_PREFIX="/aidlc/${ENVIRONMENT_NAME:-}"
CLOUDFRONT_PREFIX_LIST_NAME="com.amazonaws.global.cloudfront.origin-facing"
# CloudFront reaches the internal NLB through this VPC origin. The
# distribution's origin starts out as PLACEHOLDER_ORIGIN (see the template)
# and goes back to it on teardown, so the VPC origin can be deleted.
VPC_ORIGIN_NAME="${CLUSTER}-${REGION}"
VPC_ORIGIN_ID=""
PLACEHOLDER_ORIGIN="placeholder.example.com"
ORIGIN_READ_TIMEOUT=120
ORIGIN_KEEPALIVE_TIMEOUT=30
BOOTSTRAP_IMAGE="public.ecr.aws/docker/library/postgres:17-alpine@sha256:69bacad2d537e24ac7f3e54cf875c3f0c2e8a985a40db3f63d27ab777748cd67"
CODER_API="http://127.0.0.1:18080"
CODER_SESSION_TOKEN=""
WORKDIR="$(mktemp -d)"
PORT_FORWARD_PID=""

log() { printf '>>> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }

require_env() {
  local name
  for name in "$@"; do
    if [ -z "${!name:-}" ]; then
      echo "ERROR: ${name} is not set." >&2
      exit 1
    fi
  done
}

# Retry "$@" up to $1 times, $2 seconds apart.
retry() {
  local attempts="$1" delay="$2" i
  shift 2
  for ((i = 1; i <= attempts; i++)); do
    if "$@"; then
      return 0
    fi
    [ "$i" -lt "$attempts" ] && sleep "$delay"
  done
  return 1
}

build_log_hint() {
  echo "See CodeBuild build ${CODEBUILD_BUILD_ID:-<unknown>} logs for details."
}

# --- CloudFormation signalling ---------------------------------------------

signal_wait_condition() {
  local status="$1" reason="$2" body
  [ -n "${WAIT_HANDLE_URL:-}" ] || return 0
  body="$(jq -cn --arg s "$status" --arg r "$reason" \
    '{Status: $s, Reason: $r, UniqueId: "aidlc-deploy", Data: $r}')"
  curl -sS -f -X PUT -H 'Content-Type:' --data-binary "$body" "$WAIT_HANDLE_URL" > /dev/null ||
    warn "could not signal the CloudFormation wait condition"
}

send_cfn_response() {
  local status="$1" reason="$2" body
  [ -n "${CFN_RESPONSE_URL:-}" ] || return 0
  body="$(jq -cn --arg s "$status" --arg r "$reason" \
    --arg stack "${CFN_STACK_ID:-}" --arg req "${CFN_REQUEST_ID:-}" \
    --arg lid "${CFN_LOGICAL_RESOURCE_ID:-}" --arg pid "${CFN_PHYSICAL_RESOURCE_ID:-}" \
    '{Status: $s, Reason: $r, StackId: $stack, RequestId: $req,
      LogicalResourceId: $lid, PhysicalResourceId: $pid}')"
  curl -sS -f -X PUT -H 'Content-Type:' --data-binary "$body" "$CFN_RESPONSE_URL" > /dev/null ||
    warn "could not send the CloudFormation custom resource response"
}

on_exit() {
  local rc=$?
  set +e
  stop_port_forward
  case "$ACTION" in
    deploy)
      if [ "$rc" -eq 0 ]; then
        signal_wait_condition SUCCESS "Coder is available at https://${CLOUDFRONT_DOMAIN}"
        send_cfn_response SUCCESS "Coder is available at https://${CLOUDFRONT_DOMAIN}"
      else
        signal_wait_condition FAILURE "Coder deployment failed. $(build_log_hint)"
        send_cfn_response FAILED "Coder deployment failed. $(build_log_hint)"
      fi
      ;;
    teardown)
      if [ "$rc" -eq 0 ]; then
        send_cfn_response SUCCESS "Teardown complete"
      else
        send_cfn_response FAILED "Teardown failed. $(build_log_hint)"
      fi
      ;;
  esac
  rm -rf "$WORKDIR"
  exit "$rc"
}

# --- Helpers ----------------------------------------------------------------

cluster_exists() {
  aws eks describe-cluster --name "$CLUSTER" --region "$REGION" > /dev/null 2>&1
}

update_kubeconfig() {
  aws eks update-kubeconfig --name "$CLUSTER" --region "$REGION" > /dev/null
}

# Starts a port-forward to Coder and waits until Coder answers on it. A node
# that Auto Mode has just launched refuses kubelet connections ("tls:
# internal error") until its serving certificate is issued, so the
# port-forward is restarted until Coder answers, for up to 5 minutes.
start_port_forward() {
  local i
  for ((i = 1; i <= 30; i++)); do
    if [ -z "$PORT_FORWARD_PID" ] || ! kill -0 "$PORT_FORWARD_PID" 2> /dev/null; then
      if [ -n "$PORT_FORWARD_PID" ]; then
        wait "$PORT_FORWARD_PID" 2> /dev/null || true
        log "kubectl port-forward exited ($(tail -n 1 "${WORKDIR}/port-forward.log")); retrying"
      fi
      kubectl -n "$NAMESPACE" port-forward "svc/${RELEASE}" 18080:80 > "${WORKDIR}/port-forward.log" 2>&1 &
      PORT_FORWARD_PID=$!
      sleep 2
    fi
    curl -fs -o /dev/null "${CODER_API}/healthz" && return 0
    sleep 8
  done
  cat "${WORKDIR}/port-forward.log" >&2
  echo "ERROR: Coder did not answer on the port-forward." >&2
  return 1
}

stop_port_forward() {
  if [ -n "$PORT_FORWARD_PID" ]; then
    kill "$PORT_FORWARD_PID" 2> /dev/null || true
    wait "$PORT_FORWARD_PID" 2> /dev/null || true
    PORT_FORWARD_PID=""
  fi
}

# coder_api <method> <path> [body]: call the Coder API over the port-forward
# as the first admin and print the response body. Fails on non-2xx. Request
# bodies are never printed.
coder_api() {
  local method="$1" path="$2" body="${3:-}" status out="${WORKDIR}/coder-api.json"
  local args=(-s -o "$out" -w '%{http_code}' -X "$method" -H "Coder-Session-Token: ${CODER_SESSION_TOKEN}")
  [ -n "$body" ] && args+=(-H 'Content-Type: application/json' --data-binary "$body")
  status="$(curl "${args[@]}" "${CODER_API}${path}")"
  if [ "${status:0:1}" != "2" ]; then
    echo "ERROR: ${method} ${path} returned HTTP ${status}:" >&2
    cat "$out" >&2
    return 1
  fi
  cat "$out"
}

# Signs in as the first admin. Returns 1 (with a warning) if the password
# was changed after the first deployment.
coder_login() {
  local status
  start_port_forward
  status="$(curl -s -o "${WORKDIR}/login.json" -w '%{http_code}' -X POST \
    -H 'Content-Type: application/json' \
    --data-binary "$(jq -cn --arg e "$CODER_ADMIN_EMAIL" --arg p "$CODER_ADMIN_PASSWORD" '{email: $e, password: $p}')" \
    "${CODER_API}/api/v2/users/login")"
  if [ "$status" != "201" ]; then
    warn "could not sign in to Coder as ${CODER_ADMIN_EMAIL} (HTTP ${status})."
    rm -f "${WORKDIR}/login.json"
    return 1
  fi
  CODER_SESSION_TOKEN="$(jq -r '.session_token' "${WORKDIR}/login.json")"
  rm -f "${WORKDIR}/login.json"
}

coder_logout() {
  [ -n "$CODER_SESSION_TOKEN" ] && coder_api POST /api/v2/users/logout '{}' > /dev/null || true
  CODER_SESSION_TOKEN=""
}

# jwt_claim <JWT> <claim>: print a claim from the JWT payload (unverified;
# coderd verifies the license).
jwt_claim() {
  local payload
  payload="$(cut -d. -f2 <<< "$1" | tr '_-' '/+')"
  while ((${#payload} % 4)); do payload+="="; done
  base64 -d <<< "$payload" 2> /dev/null | jq -r --arg c "$2" '.[$c] // empty'
}

# --- Deploy -----------------------------------------------------------------

prepare_namespaces() {
  local ns
  for ns in "$NAMESPACE" "$WORKSPACE_NAMESPACE"; do
    kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f -
  done
  # Workspace pods don't talk to the Kubernetes API, so they get no token;
  # EKS Pod Identity credentials are injected separately.
  kubectl apply -f - << EOF
apiVersion: v1
kind: ServiceAccount
metadata:
  name: ${WORKSPACE_SERVICE_ACCOUNT}
  namespace: ${WORKSPACE_NAMESPACE}
  labels:
    app.kubernetes.io/part-of: coder
    app.kubernetes.io/component: workspace
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: default
  namespace: ${WORKSPACE_NAMESPACE}
automountServiceAccountToken: false
EOF
}

# Auto Mode node pool for coderd and the deployment's own Jobs, on the
# built-in "default" NodeClass (private subnets). Tainted, so only pods that
# tolerate it run there. Non-burstable AMD instances; xlarge fits one coderd
# replica (2 vCPU, 4 GiB) plus the Coder provisioners and relay daemon later.
apply_node_pools() {
  log "Applying the ${CONTROL_PLANE_NODE_POOL} node pool"
  kubectl apply -f - << EOF
apiVersion: karpenter.sh/v1
kind: NodePool
metadata:
  name: ${CONTROL_PLANE_NODE_POOL}
  labels:
    app.kubernetes.io/part-of: coder
spec:
  template:
    spec:
      nodeClassRef:
        group: eks.amazonaws.com
        kind: NodeClass
        name: default
      taints:
        - key: ${NODE_POOL_TAINT_KEY}
          value: ${CONTROL_PLANE_NODE_POOL}
          effect: NoSchedule
      requirements:
        - key: karpenter.sh/capacity-type
          operator: In
          values: ["on-demand"]
        - key: node.kubernetes.io/instance-type
          operator: In
          values: ["m7a.xlarge", "m6a.xlarge", "m7a.2xlarge", "m6a.2xlarge"]
      expireAfter: 336h
      terminationGracePeriod: 1h
  limits:
    cpu: "32"
    memory: 128Gi
  disruption:
    consolidationPolicy: WhenEmpty
    consolidateAfter: 5m
EOF
}

# Create the passwordless coder_iam database role for coderd and make it the
# owner of the Coder database, so coderd never holds the master's privileges.
# PostgreSQL 16+ only lets the master hand the database over to a role it can
# SET ROLE to, so the master is a member of coder_iam for that one
# transaction and never inherits from it (coder_iam holds rds_iam, which
# would force the master onto IAM authentication). CONNECT on postgres and
# template1 is revoked from PUBLIC. CodeBuild runs outside the VPC, so an
# in-cluster Job runs psql with the RDS-managed master credential, which is
# removed again afterwards. If the Job fails but the database was
# bootstrapped before (coder-db-url exists), the failure only warns.
bootstrap_database() {
  local job="coder-db-bootstrap" i succeeded failed

  log "Bootstrapping RDS IAM authentication for ${DB_IAM_USER}"
  kubectl -n "$NAMESPACE" create secret generic "$job" \
    --from-literal=PGHOST="$DB_HOST" \
    --from-literal=PGPORT="$DB_PORT" \
    --from-literal=PGDATABASE="$DB_NAME" \
    --from-literal=PGUSER="$DB_MASTER_USERNAME" \
    --from-literal=PGPASSWORD="$DB_MASTER_PASSWORD" \
    --from-literal=PGSSLMODE=require \
    --from-literal=IAM_USER="$DB_IAM_USER" \
    --dry-run=client -o yaml | kubectl apply -f - > /dev/null

  kubectl -n "$NAMESPACE" delete job "$job" --ignore-not-found --wait=true > /dev/null
  kubectl apply -f - << EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: ${job}
  namespace: ${NAMESPACE}
spec:
  backoffLimit: 3
  ttlSecondsAfterFinished: 600
  template:
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      nodeSelector:
        karpenter.sh/nodepool: ${CONTROL_PLANE_NODE_POOL}
      tolerations:
        - key: ${NODE_POOL_TAINT_KEY}
          operator: Equal
          value: ${CONTROL_PLANE_NODE_POOL}
          effect: NoSchedule
      securityContext:
        runAsNonRoot: true
        runAsUser: 70
        runAsGroup: 70
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: psql
          image: ${BOOTSTRAP_IMAGE}
          envFrom:
            - secretRef:
                name: ${job}
          resources:
            requests: { cpu: 50m, memory: 64Mi }
            limits: { memory: 128Mi }
          securityContext:
            allowPrivilegeEscalation: false
            capabilities:
              drop: ["ALL"]
          command:
            - /bin/sh
            - -c
            - |
              set -eu
              if [ "\$(psql -tAc "SELECT 1 FROM pg_roles WHERE rolname = '\${IAM_USER}'")" != "1" ]; then
                psql -v ON_ERROR_STOP=1 -c "CREATE ROLE \"\${IAM_USER}\" WITH LOGIN;"
              fi
              psql -v ON_ERROR_STOP=1 --single-transaction \\
                -c "GRANT \"\${IAM_USER}\" TO \"\${PGUSER}\" WITH INHERIT FALSE, SET TRUE;" \\
                -c "ALTER DATABASE \"\${PGDATABASE}\" OWNER TO \"\${IAM_USER}\";" \\
                -c "REVOKE \"\${IAM_USER}\" FROM \"\${PGUSER}\";" \\
                -c "GRANT rds_iam TO \"\${IAM_USER}\";"
              for db in postgres template1; do
                if [ "\$db" = "\$PGDATABASE" ]; then continue; fi
                psql -v ON_ERROR_STOP=1 \\
                  -c "GRANT CONNECT ON DATABASE \"\$db\" TO \"\${PGUSER}\";" \\
                  -c "REVOKE CONNECT ON DATABASE \"\$db\" FROM PUBLIC;" \\
                  || echo "WARNING: could not revoke CONNECT on database \$db from PUBLIC."
              done
              echo "RDS IAM bootstrap complete for \${IAM_USER}."
EOF

  succeeded=""
  for ((i = 1; i <= 60; i++)); do
    succeeded="$(kubectl -n "$NAMESPACE" get job "$job" -o jsonpath='{.status.succeeded}')"
    failed="$(kubectl -n "$NAMESPACE" get job "$job" -o jsonpath='{.status.failed}')"
    [ "${succeeded:-0}" -ge 1 ] && break
    [ "${failed:-0}" -gt 3 ] && break
    sleep 10
  done
  for ((i = 1; i <= 6; i++)); do
    kubectl -n "$NAMESPACE" logs "job/${job}" && break
    sleep 10
  done
  kubectl -n "$NAMESPACE" delete secret "$job" --ignore-not-found > /dev/null
  if [ "${succeeded:-0}" -lt 1 ]; then
    if kubectl -n "$NAMESPACE" get secret coder-db-url > /dev/null 2>&1; then
      warn "the database bootstrap Job did not succeed. The database was bootstrapped before, so the deployment continues with that setup."
      kubectl -n "$NAMESPACE" delete job "$job" --ignore-not-found > /dev/null
      return 0
    fi
    echo "ERROR: the database bootstrap Job did not succeed." >&2
    return 1
  fi
  kubectl -n "$NAMESPACE" delete job "$job" --ignore-not-found > /dev/null

  kubectl -n "$NAMESPACE" create secret generic coder-db-url \
    --from-literal=url="postgresql://${DB_IAM_USER}@${DB_HOST}:${DB_PORT}/${DB_NAME}?sslmode=require" \
    --dry-run=client -o yaml | kubectl apply -f - > /dev/null
}

installed_coder_version() {
  local chart
  chart="$(helm list --namespace "$NAMESPACE" --filter "^${RELEASE}\$" --output json |
    jq -r '.[0].chart // empty')"
  echo "${chart#coder-}"
}

# Coder can't be downgraded: the database may already have the newer
# version's migrations. A minor upgrade runs migrations, so it first takes an
# Aurora snapshot and stops every replica (Coder doesn't support rolling
# upgrades across minor versions). Patch upgrades roll.
prepare_upgrade() {
  local installed snapshot i
  installed="$(installed_coder_version)"
  if [ -z "$installed" ] || [ "$installed" = "$CODER_VERSION" ]; then
    return 0
  fi
  if [ "$(printf '%s\n' "$installed" "$CODER_VERSION" | sort -V | tail -n 1)" = "$installed" ]; then
    echo "ERROR: Coder ${installed} is installed, and this stack's CoderVersion is ${CODER_VERSION}. Coder can't be downgraded: update the stack with CoderVersion ${installed} or later." >&2
    return 1
  fi
  if [ "${installed%.*}" = "${CODER_VERSION%.*}" ]; then
    log "Patch upgrade ${installed} -> ${CODER_VERSION} (rolling)"
    return 0
  fi

  snapshot="aidlc-${ENVIRONMENT_NAME}-coder-${installed//./-}-$(date -u +%Y%m%d%H%M%S)"
  log "Minor upgrade ${installed} -> ${CODER_VERSION}: snapshotting ${DB_CLUSTER_ID} as ${snapshot}"
  aws rds create-db-cluster-snapshot --region "$REGION" \
    --db-cluster-identifier "$DB_CLUSTER_ID" --db-cluster-snapshot-identifier "$snapshot" > /dev/null
  aws rds wait db-cluster-snapshot-available --region "$REGION" --db-cluster-snapshot-identifier "$snapshot"
  log "Stopping every coderd replica before the migrations"
  kubectl -n "$NAMESPACE" scale "deployment/${RELEASE}" --replicas=0
  for ((i = 1; i <= 60; i++)); do
    [ -z "$(kubectl -n "$NAMESPACE" get pods -o name \
      -l "app.kubernetes.io/name=coder,app.kubernetes.io/instance=${RELEASE}")" ] && return 0
    sleep 10
  done
  echo "ERROR: coderd pods were still running 10 minutes after scaling to zero." >&2
  return 1
}

restrict_load_balancer() {
  local prefix_list_id cidrs
  prefix_list_id="$(aws ec2 describe-managed-prefix-lists --region "$REGION" \
    --filters "Name=prefix-list-name,Values=${CLOUDFRONT_PREFIX_LIST_NAME}" \
    --query 'PrefixLists[0].PrefixListId' --output text)"
  if [ -z "$prefix_list_id" ] || [ "$prefix_list_id" = "None" ]; then
    echo "ERROR: managed prefix list ${CLOUDFRONT_PREFIX_LIST_NAME} not found in ${REGION}." >&2
    return 1
  fi
  cidrs="$(aws ec2 get-managed-prefix-list-entries --region "$REGION" \
    --prefix-list-id "$prefix_list_id" --query 'Entries[].Cidr' --output json)"
  log "Restricting the Coder load balancer to $(jq length <<< "$cidrs") CloudFront origin-facing ranges (${prefix_list_id})"
  kubectl -n "$NAMESPACE" patch service "$RELEASE" --type merge \
    -p "$(jq -cn --argjson c "$cidrs" '{spec: {loadBalancerSourceRanges: $c}}')" > /dev/null
}

install_coder() {
  local values="${WORKDIR}/coder-values.yaml" installed

  cp "${SCRIPT_DIR}/coder-values.yaml" "$values"
  sed -i \
    -e "s|AIDLC_ACCESS_URL|https://${CLOUDFRONT_DOMAIN}|g" \
    -e "s|AIDLC_AWS_REGION|${REGION}|g" \
    -e "s|AIDLC_CLUSTER_NAME|${CLUSTER}|g" \
    -e "s|AIDLC_LB_SUBNETS|${PRIVATE_SUBNET_1},${PRIVATE_SUBNET_2}|g" \
    -e "s|AIDLC_VPC_CIDR|${VPC_CIDR}|g" \
    "$values"

  helm repo add coder-v2 https://helm.coder.com/v2 --force-update > /dev/null
  installed="$(installed_coder_version)"
  prepare_upgrade
  log "Installing Coder ${CODER_VERSION} with Helm (${CODER_REPLICAS} replicas)"
  helm upgrade --install "$RELEASE" coder-v2/coder --namespace "$NAMESPACE" \
    --version "$CODER_VERSION" --values "$values" --set "coder.replicaCount=${CODER_REPLICAS}"

  # Lock the NLB down to CloudFront before it is provisioned.
  restrict_load_balancer

  # Same version: Helm doesn't replace the pods, so restart them to pick up a
  # recreated coder-db-url secret.
  if [ "$installed" = "$CODER_VERSION" ]; then
    kubectl -n "$NAMESPACE" rollout restart "deployment/${RELEASE}" > /dev/null
  fi
  kubectl -n "$NAMESPACE" rollout status "deployment/${RELEASE}" --timeout=20m
}

# Create the first Owner account over a port-forward, before the deployment
# is reachable through CloudFront, so nobody else can claim it.
create_first_admin() {
  local status body

  start_port_forward
  status="$(curl -s -o /dev/null -w '%{http_code}' "${CODER_API}/api/v2/users/first")"
  case "$status" in
    200)
      log "The first Coder user already exists; skipping admin creation."
      ;;
    404)
      log "Creating the first Coder admin ${CODER_ADMIN_USERNAME} <${CODER_ADMIN_EMAIL}>"
      body="$(jq -cn --arg e "$CODER_ADMIN_EMAIL" --arg u "$CODER_ADMIN_USERNAME" \
        --arg p "$CODER_ADMIN_PASSWORD" \
        '{email: $e, username: $u, name: "Coder Admin", password: $p, trial: false}')"
      status="$(curl -s -o "${WORKDIR}/first-user.json" -w '%{http_code}' \
        -X POST -H 'Content-Type: application/json' --data-binary "$body" \
        "${CODER_API}/api/v2/users/first")"
      if [ "$status" != "201" ]; then
        echo "ERROR: creating the first user returned HTTP ${status}:" >&2
        cat "${WORKDIR}/first-user.json" >&2
        return 1
      fi
      ;;
    *)
      echo "ERROR: GET /api/v2/users/first returned HTTP ${status}." >&2
      return 1
      ;;
  esac
}

# Apply the Premium license from the stack, unless coderd already has it
# (a license's uuid is its JWT ID).
apply_license() {
  local id
  if [ -z "${CODER_LICENSE:-}" ]; then
    log "No Coder license in the stack; Premium features stay off."
    return 0
  fi
  coder_login || { warn "license not applied; add it in Coder under Deployment > Licenses."; return 0; }
  id="$(jwt_claim "$CODER_LICENSE" jti)"
  if [ -n "$id" ] && coder_api GET /api/v2/licenses | jq -e --arg id "$id" 'any(.[]; .uuid == $id)' > /dev/null; then
    log "The Coder license ${id} is already applied."
  else
    log "Applying the Coder license ${id:-(no ID)}"
    coder_api POST /api/v2/licenses "$(jq -cn --arg l "$CODER_LICENSE" '{license: $l}')" > /dev/null
  fi
  coder_api GET /api/v2/entitlements |
    jq -r '"Entitlements: high_availability=\(.features.high_availability.entitlement), errors=\(.errors | length), warnings=\(.warnings | length)"'
  coder_logout
}

load_balancer_hostname() {
  kubectl -n "$NAMESPACE" get service "$RELEASE" \
    -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2> /dev/null
}

# Prints the ID of this stack's CloudFront VPC origin, if it exists.
find_vpc_origin() {
  local marker="" page id
  while :; do
    page="$(aws cloudfront list-vpc-origins ${marker:+--marker "$marker"} --output json)"
    id="$(jq -r --arg n "$VPC_ORIGIN_NAME" \
      '[.VpcOriginList.Items // [] | .[] | select(.Name == $n)][0].Id // empty' <<< "$page")"
    if [ -n "$id" ]; then
      echo "$id"
      return 0
    fi
    marker="$(jq -r '.VpcOriginList.NextMarker // empty' <<< "$page")"
    [ -n "$marker" ] || return 0
  done
}

vpc_origin_status() {
  aws cloudfront get-vpc-origin --id "$1" --query 'VpcOrigin.Status' --output text
}

wait_vpc_origin_deployed() {
  local id="$1" status="" i
  for ((i = 1; i <= 60; i++)); do
    status="$(vpc_origin_status "$id")"
    [ "$status" = "Deployed" ] && return 0
    log "Waiting for CloudFront VPC origin ${id} to deploy (${status}, ${i}/60)"
    sleep 30
  done
  echo "ERROR: CloudFront VPC origin ${id} is ${status}, not Deployed." >&2
  return 1
}

# Create (or repoint) the CloudFront VPC origin for the internal NLB and set
# VPC_ORIGIN_ID.
ensure_vpc_origin() {
  local lb_arn="$1" config tags current

  config="$(jq -cn --arg n "$VPC_ORIGIN_NAME" --arg a "$lb_arn" \
    '{Name: $n, Arn: $a, HTTPPort: 80, HTTPSPort: 443, OriginProtocolPolicy: "http-only"}')"
  VPC_ORIGIN_ID="$(find_vpc_origin)"
  if [ -z "$VPC_ORIGIN_ID" ]; then
    log "Creating CloudFront VPC origin ${VPC_ORIGIN_NAME}"
    tags="$(jq -cn --arg s "$STACK_NAME" --arg e "$ENVIRONMENT_NAME" \
      '{Items: [{Key: "aidlc:stack", Value: $s}, {Key: "aidlc:environment", Value: $e}]}')"
    VPC_ORIGIN_ID="$(aws cloudfront create-vpc-origin --vpc-origin-endpoint-config "$config" \
      --tags "$tags" --query 'VpcOrigin.Id' --output text)"
  else
    current="$(aws cloudfront get-vpc-origin --id "$VPC_ORIGIN_ID" --output json)"
    if [ "$(jq -r '.VpcOrigin.VpcOriginEndpointConfig.Arn' <<< "$current")" != "$lb_arn" ]; then
      wait_vpc_origin_deployed "$VPC_ORIGIN_ID"
      current="$(aws cloudfront get-vpc-origin --id "$VPC_ORIGIN_ID" --output json)"
      log "Pointing CloudFront VPC origin ${VPC_ORIGIN_ID} at ${lb_arn}"
      aws cloudfront update-vpc-origin --id "$VPC_ORIGIN_ID" \
        --if-match "$(jq -r '.ETag' <<< "$current")" \
        --vpc-origin-endpoint-config "$config" > /dev/null
    fi
  fi
  wait_vpc_origin_deployed "$VPC_ORIGIN_ID"
  log "CloudFront VPC origin ${VPC_ORIGIN_ID} is deployed"
}

connect_cloudfront() {
  local hostname="" i lb_arn config etag

  for ((i = 1; i <= 40; i++)); do
    hostname="$(load_balancer_hostname || true)"
    [ -n "$hostname" ] && break
    log "Waiting for the load balancer hostname (${i}/40)"
    sleep 30
  done
  if [ -z "$hostname" ]; then
    echo "ERROR: the Coder load balancer never got a hostname." >&2
    kubectl -n "$NAMESPACE" describe service "$RELEASE" >&2 || true
    return 1
  fi
  log "Load balancer: ${hostname}"

  lb_arn="$(aws elbv2 describe-load-balancers --region "$REGION" \
    --query "LoadBalancers[?DNSName=='${hostname}'].LoadBalancerArn | [0]" --output text)"
  if [ -z "$lb_arn" ] || [ "$lb_arn" = "None" ]; then
    echo "ERROR: no load balancer has the DNS name ${hostname}." >&2
    return 1
  fi
  log "Waiting for load balancer ${lb_arn} to become active"
  aws elbv2 wait load-balancer-available --region "$REGION" --load-balancer-arns "$lb_arn"
  ensure_vpc_origin "$lb_arn"

  config="$(aws cloudfront get-distribution-config --id "$CLOUDFRONT_DISTRIBUTION_ID")"
  if jq -e --arg h "$hostname" --arg id "$VPC_ORIGIN_ID" \
    '.DistributionConfig.Origins.Items[0] | .DomainName == $h and .VpcOriginConfig.VpcOriginId == $id' \
    <<< "$config" > /dev/null; then
    log "CloudFront already uses the VPC origin."
  else
    log "Pointing CloudFront ${CLOUDFRONT_DISTRIBUTION_ID} at VPC origin ${VPC_ORIGIN_ID} (${hostname})"
    etag="$(jq -r '.ETag' <<< "$config")"
    jq --arg h "$hostname" --arg id "$VPC_ORIGIN_ID" \
      --argjson r "$ORIGIN_READ_TIMEOUT" --argjson k "$ORIGIN_KEEPALIVE_TIMEOUT" \
      '.DistributionConfig | .Origins.Items[0] |= (del(.CustomOriginConfig) | .DomainName = $h
        | .VpcOriginConfig = {VpcOriginId: $id, OriginReadTimeout: $r, OriginKeepaliveTimeout: $k})' \
      <<< "$config" > "${WORKDIR}/distribution-config.json"
    aws cloudfront update-distribution --id "$CLOUDFRONT_DISTRIBUTION_ID" \
      --distribution-config "file://${WORKDIR}/distribution-config.json" \
      --if-match "$etag" > /dev/null
  fi
  log "Waiting for CloudFront to finish deploying"
  aws cloudfront wait distribution-deployed --id "$CLOUDFRONT_DISTRIBUTION_ID"
}

check_health() {
  local url="https://${CLOUDFRONT_DOMAIN}/api/v2/buildinfo" i status=""
  for ((i = 1; i <= 30; i++)); do
    status="$(curl -s -o /dev/null -w '%{http_code}' -m 10 "$url" || true)"
    if [ "$status" = "200" ]; then
      log "Coder is healthy at https://${CLOUDFRONT_DOMAIN}"
      return 0
    fi
    log "Waiting for ${url} (HTTP ${status:-none}, ${i}/30)"
    sleep 20
  done
  echo "ERROR: ${url} did not return HTTP 200." >&2
  kubectl -n "$NAMESPACE" get pods -o wide >&2 || true
  return 1
}

# The workspace image build runs in parallel with the cluster; templates
# need its images, so the deployment fails if it failed.
wait_image_build() {
  local status="" i
  if [ -z "${IMAGE_BUILD_ID:-}" ]; then
    warn "no workspace image build ID; not waiting for the images."
    return 0
  fi
  for ((i = 1; i <= 120; i++)); do
    status="$(aws codebuild batch-get-builds --region "$REGION" --ids "$IMAGE_BUILD_ID" \
      --query 'builds[0].buildStatus' --output text)"
    [ "$status" != "IN_PROGRESS" ] && break
    log "Waiting for workspace image build ${IMAGE_BUILD_ID} (${i}/120)"
    sleep 30
  done
  if [ "$status" != "SUCCEEDED" ]; then
    echo "ERROR: workspace image build ${IMAGE_BUILD_ID} is ${status}. See the /aidlc/${ENVIRONMENT_NAME}/image-build log group." >&2
    return 1
  fi
  log "Workspace images for ${REPOSITORY_COMMIT} are built"
}

publish_parameters() {
  local name value
  while read -r name value; do
    aws ssm put-parameter --region "$REGION" --overwrite --type String \
      --name "${SSM_PREFIX}/${name}" --value "$value" > /dev/null
  done << EOF
cluster-name ${CLUSTER}
region ${REGION}
coder-url https://${CLOUDFRONT_DOMAIN}
coder-version ${CODER_VERSION}
repository-commit ${REPOSITORY_COMMIT}
EOF
}

deploy() {
  require_env REGION CLUSTER STACK_NAME ENVIRONMENT_NAME CODER_VERSION CODER_REPLICAS \
    VPC_CIDR PRIVATE_SUBNET_1 PRIVATE_SUBNET_2 DB_CLUSTER_ID DB_HOST DB_PORT DB_NAME \
    DB_MASTER_USERNAME DB_MASTER_PASSWORD CODER_ADMIN_EMAIL CODER_ADMIN_USERNAME \
    CODER_ADMIN_PASSWORD CLOUDFRONT_DISTRIBUTION_ID CLOUDFRONT_DOMAIN REPOSITORY_COMMIT

  update_kubeconfig
  prepare_namespaces
  apply_node_pools
  bootstrap_database
  install_coder
  create_first_admin
  apply_license
  stop_port_forward
  connect_cloudfront
  check_health
  wait_image_build
  publish_parameters
}

# --- Teardown ---------------------------------------------------------------

load_balancers_in_vpc() {
  aws elbv2 describe-load-balancers --region "$REGION" \
    --query "length(LoadBalancers[?VpcId=='${VPC_ID}'])" --output text
}

remove_kubernetes_resources() {
  local ns name i

  update_kubeconfig
  if helm status "$RELEASE" --namespace "$NAMESPACE" > /dev/null 2>&1; then
    log "Uninstalling Coder"
    helm uninstall "$RELEASE" --namespace "$NAMESPACE" --wait --timeout 10m || warn "helm uninstall failed"
  fi

  log "Deleting LoadBalancer services"
  kubectl get services --all-namespaces -o json |
    jq -r '.items[] | select(.spec.type == "LoadBalancer") | "\(.metadata.namespace) \(.metadata.name)"' |
    while read -r ns name; do
      kubectl -n "$ns" delete service "$name" --wait=false || true
    done

  log "Deleting the ${WORKSPACE_NAMESPACE} and ${NAMESPACE} namespaces (workspaces and their volumes)"
  kubectl delete namespace "$WORKSPACE_NAMESPACE" "$NAMESPACE" --ignore-not-found --timeout=15m ||
    warn "namespace deletion timed out"
  kubectl delete pvc --all --all-namespaces --wait=false || true

  for ((i = 1; i <= 30; i++)); do
    [ "$(kubectl get pv -o name | wc -l)" -eq 0 ] && break
    log "Waiting for persistent volumes to be released (${i}/30)"
    sleep 20
  done
  [ "$(kubectl get pv -o name | wc -l)" -eq 0 ] || warn "some persistent volumes remain; their EBS volumes may need manual cleanup"

  log "Deleting the Coder node pools"
  kubectl delete nodepools.karpenter.sh -l app.kubernetes.io/part-of=coder --ignore-not-found --wait=false || true

  for ((i = 1; i <= 45; i++)); do
    [ "$(load_balancers_in_vpc)" = "0" ] && return 0
    log "Waiting for load balancers in ${VPC_ID} to be deleted (${i}/45)"
    sleep 20
  done
  warn "load balancers still exist in ${VPC_ID}"
}

# Point the distribution back at the placeholder origin so the VPC origin is
# no longer in use. CloudFront deploys the change while Kubernetes resources
# are removed; delete_vpc_origin waits for it.
detach_cloudfront_origin() {
  local config etag
  [ -n "${CLOUDFRONT_DISTRIBUTION_ID:-}" ] || return 0
  config="$(aws cloudfront get-distribution-config --id "$CLOUDFRONT_DISTRIBUTION_ID")"
  if ! jq -e '.DistributionConfig.Origins.Items[0].VpcOriginConfig' <<< "$config" > /dev/null; then
    return 0
  fi
  log "Pointing CloudFront ${CLOUDFRONT_DISTRIBUTION_ID} back at ${PLACEHOLDER_ORIGIN}"
  etag="$(jq -r '.ETag' <<< "$config")"
  jq --arg h "$PLACEHOLDER_ORIGIN" \
    --argjson r "$ORIGIN_READ_TIMEOUT" --argjson k "$ORIGIN_KEEPALIVE_TIMEOUT" \
    '.DistributionConfig | .Origins.Items[0] |= (del(.VpcOriginConfig) | .DomainName = $h
      | .CustomOriginConfig = {HTTPPort: 80, HTTPSPort: 443, OriginProtocolPolicy: "http-only",
          OriginSslProtocols: {Quantity: 1, Items: ["TLSv1.2"]},
          OriginReadTimeout: $r, OriginKeepaliveTimeout: $k})' \
    <<< "$config" > "${WORKDIR}/distribution-config.json"
  aws cloudfront update-distribution --id "$CLOUDFRONT_DISTRIBUTION_ID" \
    --distribution-config "file://${WORKDIR}/distribution-config.json" \
    --if-match "$etag" > /dev/null
}

delete_vpc_origin_once() {
  local id="$1" etag
  etag="$(aws cloudfront get-vpc-origin --id "$id" --query 'ETag' --output text)" || return 1
  aws cloudfront delete-vpc-origin --id "$id" --if-match "$etag" > /dev/null
}

# Delete the VPC origin and wait until it is gone, so CloudFront releases its
# network interfaces in the private subnets before the VPC is deleted.
delete_vpc_origin() {
  local id i
  id="$(find_vpc_origin)"
  [ -n "$id" ] || return 0

  if [ -n "${CLOUDFRONT_DISTRIBUTION_ID:-}" ]; then
    log "Waiting for CloudFront to finish deploying"
    aws cloudfront wait distribution-deployed --id "$CLOUDFRONT_DISTRIBUTION_ID"
  fi
  if [ "$(vpc_origin_status "$id")" != "Deleting" ]; then
    log "Deleting CloudFront VPC origin ${id}"
    # Fails while the VPC origin is still deploying or in use; retry.
    retry 20 30 delete_vpc_origin_once "$id"
  fi
  for ((i = 1; i <= 60; i++)); do
    aws cloudfront get-vpc-origin --id "$id" > /dev/null 2>&1 || return 0
    log "Waiting for CloudFront VPC origin ${id} to be deleted (${i}/60)"
    sleep 30
  done
  echo "ERROR: CloudFront VPC origin ${id} was not deleted." >&2
  return 1
}

# Delete every object version and delete marker, so CloudFormation can
# delete the versioned bucket.
empty_terraform_state() {
  local batch
  [ -n "${TF_STATE_BUCKET:-}" ] || return 0
  log "Emptying s3://${TF_STATE_BUCKET}"
  while :; do
    batch="$(aws s3api list-object-versions --region "$REGION" --bucket "$TF_STATE_BUCKET" \
      --max-items 1000 --output json 2> /dev/null |
      jq -c '{Objects: [(.Versions // [])[], (.DeleteMarkers // [])[] | {Key, VersionId}], Quiet: true}')" || return 0
    [ "$(jq '.Objects | length' <<< "$batch")" -eq 0 ] && return 0
    aws s3api delete-objects --region "$REGION" --bucket "$TF_STATE_BUCKET" --delete "$batch" > /dev/null
  done
}

teardown() {
  require_env REGION CLUSTER VPC_ID ENVIRONMENT_NAME

  detach_cloudfront_origin
  if cluster_exists; then
    remove_kubernetes_resources
  else
    log "EKS cluster ${CLUSTER} does not exist; nothing to remove in Kubernetes."
  fi
  delete_vpc_origin
  empty_terraform_state
  aws ssm delete-parameters --region "$REGION" --names \
    "${SSM_PREFIX}/cluster-name" "${SSM_PREFIX}/region" "${SSM_PREFIX}/coder-url" \
    "${SSM_PREFIX}/coder-version" "${SSM_PREFIX}/repository-commit" > /dev/null || true
}

# --- Main -------------------------------------------------------------------

case "$ACTION" in
  deploy | teardown) ;;
  *)
    echo "Usage: $0 deploy|teardown" >&2
    exit 2
    ;;
esac

trap on_exit EXIT
"$ACTION"
