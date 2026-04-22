#!/usr/bin/env bash
# Drives sustained load at the LLMInferenceService's external URL so the
# KEDA ScaledObject trips and the decode Deployment scales out.
#
# Requires `hey` — brew install hey / dnf install hey-bin / etc.

set -euo pipefail

NAMESPACE="${NAMESPACE:-demo-llm}"
LIS_NAME="${LIS_NAME:-model}"
MODEL="${MODEL:-granite-3.1-8b-instruct}"
DURATION="${DURATION:-600s}"
CONCURRENCY="${CONCURRENCY:-200}"
MAX_TOKENS="${MAX_TOKENS:-400}"

# Pull the external URL straight off the LIS status. Example shape:
#   http://<elb-hostname>/<namespace>/<lis-name>
URL="${URL:-}"
if [[ -z "${URL}" ]]; then
  URL=$(oc get llminferenceservice -n "${NAMESPACE}" "${LIS_NAME}" \
          -o jsonpath='{.status.url}' 2>/dev/null || true)
fi

if [[ -z "${URL}" ]]; then
  echo "Could not resolve LLMInferenceService URL." >&2
  echo "Check:  oc get llminferenceservice -n ${NAMESPACE} ${LIS_NAME}" >&2
  exit 1
fi

echo "Target: ${URL}"
echo "Driving ${CONCURRENCY} concurrent requests for ${DURATION}"

hey -t 0 -z "${DURATION}" -c "${CONCURRENCY}" -m POST \
  -H "Content-Type: application/json" \
  -d "{\"model\":\"${MODEL}\",\"prompt\":\"Write a long poem about colors\",\"max_tokens\":${MAX_TOKENS}}" \
  "${URL}/v1/completions"
