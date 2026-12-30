#!/usr/bin/env bash
# Phase 0 spike S6: Agent Relay prerequisites on Coder. Creates the relay
# service account with an org-scoped least-privilege custom role, mints its
# token into a Kubernetes secret, and creates a provisioner key tagged
# workload=agent-relay into another secret. Idempotent.
# Usage: CODER_URL=... CODER_SESSION_TOKEN=... CODER_BIN=coder ./s6-relay-setup.sh
set -euo pipefail
: "${CODER_URL:?}" "${CODER_SESSION_TOKEN:?}"
CODER_BIN=${CODER_BIN:-coder}
ORG=coder

ORG_ID=$("$CODER_BIN" organizations show --output json 2> /dev/null | jq -r 'if type == "array" then .[0].id else .id end')

# The CLI's `organizations roles create --stdin` returned "Resource not
# found" on 2.40.4; the API accepts the same body (PUT upserts).
curl -fsS -X PUT "${CODER_URL}/api/v2/organizations/${ORG_ID}/members/roles" \
  -H "Coder-Session-Token: ${CODER_SESSION_TOKEN}" -H 'Content-Type: application/json' \
  -d @- > /dev/null << 'EOF'
{
  "name": "agent-relay",
  "display_name": "Agent Relay",
  "site_permissions": [],
  "organization_permissions": [
    {"negate": false, "resource_type": "organization_member", "action": "read"},
    {"negate": false, "resource_type": "workspace", "action": "create"},
    {"negate": false, "resource_type": "workspace", "action": "read"},
    {"negate": false, "resource_type": "workspace", "action": "start"},
    {"negate": false, "resource_type": "workspace", "action": "update"},
    {"negate": false, "resource_type": "workspace", "action": "delete"},
    {"negate": false, "resource_type": "workspace_secret", "action": "create"}
  ],
  "user_permissions": []
}
EOF

if ! "$CODER_BIN" users show agent-relay > /dev/null 2>&1; then
  "$CODER_BIN" users create --service-account --username agent-relay --org "$ORG" > /dev/null 2>&1
fi
"$CODER_BIN" organizations -O "$ORG" members edit-roles agent-relay agent-relay > /dev/null

if ! kubectl -n coder get secret agent-relay-coderd > /dev/null 2>&1; then
  token=$("$CODER_BIN" tokens create --user agent-relay --name agent-relay-token --lifetime 8760h)
  kubectl -n coder create secret generic agent-relay-coderd --from-literal=session-token="$token" > /dev/null
  unset token
fi

if ! kubectl -n coder get secret agent-relay-provisioner-key > /dev/null 2>&1; then
  # The command prints a sentence, a blank line, then the key.
  key=$("$CODER_BIN" provisioner keys create relay-key --org "$ORG" --tag workload=agent-relay | tail -n 1 | tr -d '[:space:]')
  kubectl -n coder create secret generic agent-relay-provisioner-key --from-literal=key="$key" > /dev/null
  unset key
fi
echo "relay service account, role, token secret and provisioner key secret are in place"
