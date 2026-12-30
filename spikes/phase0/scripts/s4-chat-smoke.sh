#!/usr/bin/env bash
# Phase 0 spike S4b: send one Coder Agents chat turn to every configured chat
# model and report whether it answered. No workspace is involved.
# Usage: CODER_URL=... CODER_SESSION_TOKEN=... ./s4-chat-smoke.sh
set -euo pipefail
: "${CODER_URL:?}" "${CODER_SESSION_TOKEN:?}"

api() {
  curl -sS -X "$1" "${CODER_URL}$2" -H "Coder-Session-Token: ${CODER_SESSION_TOKEN}" \
    -H 'Content-Type: application/json' ${3:+-d "$3"}
}

ORG=$(api GET /api/v2/organizations | jq -r '.[0].id')
api GET "/api/v2/organizations/${ORG}/chats/models" \
  | jq -r '[.. | objects | select(.model? and .id? and .ai_provider_id?)] | unique_by(.id) | .[] | "\(.id) \(.model)"' \
  | while read -r id model; do
    chat=$(api POST /api/v2/chats "$(jq -n --arg o "$ORG" --arg m "$id" \
      '{organization_id: $o, model_config_id: $m, title: "smoke", content: [{type: "text", text: "Reply with exactly: OK"}]}')" | jq -r '.id')
    status=""
    for _ in $(seq 1 45); do
      c=$(api GET "/api/v2/chats/${chat}")
      status=$(jq -r '.status' <<< "$c")
      [[ $status == running || $status == pending ]] || break
      sleep 2
    done
    reply=$(api GET "/api/v2/chats/${chat}/messages" \
      | jq -r '[.. | objects | select(.role? == "assistant") | .. | objects | select(.type? == "text") | .text] | last // ""' | tr '\n' ' ' | cut -c1-60)
    err=$(jq -r '.last_error.message // .last_error.detail // ""' <<< "$c" | cut -c1-160)
    printf '%-40s %-10s reply=%-20s %s\n' "$model" "$status" "${reply:-<none>}" "$err"
  done
