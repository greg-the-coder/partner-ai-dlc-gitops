#!/usr/bin/env bash
# Phase 0 spike S4: Coder Agents + AI Gateway on Amazon Bedrock with EKS Pod
# Identity (no keys). Creates the D17 providers and models on a fresh Coder
# deployment reached through kubectl port-forward, then sends one chat turn
# to each model and prints the outcome.
# Usage: CODER_URL=http://127.0.0.1:3000 CODER_SESSION_TOKEN=... REGION=us-east-2 ./s4-agents-bedrock.sh
set -euo pipefail

: "${CODER_URL:?}" "${CODER_SESSION_TOKEN:?}" "${REGION:?}"

api() {
  local method=$1 path=$2 body=${3:-}
  curl -sS -X "$method" "${CODER_URL}${path}" \
    -H "Coder-Session-Token: ${CODER_SESSION_TOKEN}" \
    -H 'Content-Type: application/json' ${body:+-d "$body"}
}

provider() {
  local name=$1 base_url=$2 settings=$3 id
  id=$(api GET "/api/v2/ai/providers/${name}" | jq -r '.id // empty')
  if [[ -z $id ]]; then
    id=$(api POST /api/v2/ai/providers "$(jq -n --arg n "$name" --arg u "$base_url" --argjson s "$settings" \
      '{type: "bedrock", name: $n, enabled: true, base_url: $u, settings: $s}')" | jq -r '.id')
  fi
  echo "$id"
}

ORG=$(api GET /api/v2/organizations | jq -r '.[0].id')

MANTLE=$(provider bedrock-mantle "https://bedrock-mantle.${REGION}.api.aws/anthropic" \
  "{\"_type\":\"bedrock\",\"_version\":1,\"protocol\":\"mantle\",\"region\":\"${REGION}\"}")
SONNET=$(provider bedrock-claude-sonnet "https://bedrock-runtime.${REGION}.amazonaws.com" \
  "{\"_type\":\"bedrock\",\"_version\":1,\"protocol\":\"invoke-model\",\"region\":\"${REGION}\",\"model\":\"us.anthropic.claude-sonnet-5-6\",\"small_fast_model\":\"us.anthropic.claude-haiku-4-5-20251001-v1:0\"}")
OPUS=$(provider bedrock-claude-opus "https://bedrock-runtime.${REGION}.amazonaws.com" \
  "{\"_type\":\"bedrock\",\"_version\":1,\"protocol\":\"invoke-model\",\"region\":\"${REGION}\",\"model\":\"us.anthropic.claude-opus-5-6\",\"small_fast_model\":\"us.anthropic.claude-haiku-4-5-20251001-v1:0\"}")

# provider_id model display responses_api(true|false|unset) default context_limit
MODELS=(
  "$SONNET us.anthropic.claude-sonnet-5-6 Claude-Sonnet-5.6 unset true 1000000"
  "$OPUS us.anthropic.claude-opus-5-6 Claude-Opus-5.6 unset false 1000000"
  "$MANTLE anthropic.claude-haiku-4-5 Claude-Haiku-4.5 unset false 200000"
  "$MANTLE openai.gpt-5.6-terra GPT-5.6-Terra unset false 1050000"
  "$MANTLE openai.gpt-5.4 GPT-5.4 unset false 1050000"
  "$MANTLE openai.gpt-5.6-luna GPT-5.6-Luna unset false 1050000"
  "$MANTLE nvidia.nemotron-super-3-120b Nemotron-3-Super-120B false false 256000"
  "$MANTLE nvidia.nemotron-nano-3-30b Nemotron-Nano-3-30B false false 256000"
  "$MANTLE qwen.qwen3-coder-next Qwen3-Coder-Next false false 256000"
  "$MANTLE deepseek.v3.2 DeepSeek-V3.2 false false 164000"
  "$MANTLE minimax.minimax-m2.5 MiniMax-M2.5 false false 196000"
  "$MANTLE mistral.mistral-large-3-675b-instruct Mistral-Large-3 false false 256000"
)

existing=$(api GET "/api/v2/organizations/${ORG}/chats/models")
for row in "${MODELS[@]}"; do
  read -r pid model display responses is_default ctx <<< "$row"
  if jq -e --arg m "$model" '[.. | objects | select(.model? == $m)] | length > 0' <<< "$existing" > /dev/null; then
    continue
  fi
  cfg='{}'
  [[ $responses != unset ]] && cfg=$(jq -n --argjson r "$responses" '{openai_config: {use_responses_api: $r}}')
  api POST "/api/v2/organizations/${ORG}/chats/models" "$(jq -n --arg p "$pid" --arg m "$model" \
    --arg d "${display//-/ }" --argjson def "$is_default" --argjson c "$cfg" --argjson ctx "$ctx" \
    '{ai_provider_id: $p, model: $m, display_name: $d, enabled: true, is_default: $def, context_limit: $ctx, model_config: $c}')" \
    | jq -c '{model, id, error: .message}'
done
