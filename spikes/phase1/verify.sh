#!/bin/bash
# Test helper: checks a deployed environment through its CloudFront URL.
# Usage: AWS_PROFILE=... AWS_REGION=... spikes/phase1/verify.sh <stack name>
set -euo pipefail
stack="$1"
outputs="$(aws cloudformation describe-stacks --stack-name "$stack" --query 'Stacks[0].Outputs' --output json)"
out() { jq -r --arg k "$1" '.[] | select(.OutputKey == $k).OutputValue' <<< "$outputs"; }
url="$(out CoderURL)"
echo "URL: ${url}"
echo "NAT IPs: $(out NatGatewayPublicIps)"
curl -s "${url}/api/v2/buildinfo" | jq -c '{version}'
password="$(aws secretsmanager get-secret-value --secret-id "$(out CoderAdminPasswordSecretArn)" --query SecretString --output text)"
token="$(curl -s -X POST "${url}/api/v2/users/login" -H 'Content-Type: application/json' \
  -d "$(jq -cn --arg p "$password" '{email: "greg@coder.com", password: $p}')" | jq -r .session_token)"
unset password
api() { curl -s "${url}$1" -H "Coder-Session-Token: ${token}"; }
api /api/v2/entitlements | jq -c '{ha: .features.high_availability.entitlement, prebuilds: .features.workspace_prebuilds.entitlement, external_provisioners: .features.external_provisioner_daemons.entitlement, errors, warnings}'
api /api/v2/replicas | jq -c '[.[] | {hostname, relay_address, error}]'
api /api/v2/organizations/default/provisionerdaemons | jq -c '[.[] | {name, key_name, status, version, tags}]'
curl -s -o /dev/null -w 'logout HTTP %{http_code}\n' -X POST "${url}/api/v2/users/logout" -H "Coder-Session-Token: ${token}"
