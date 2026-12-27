#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

CONTEXT=default
NAMESPACE=monitoring
SERVICE=monitoring-kube-prometheus-alertmanager
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/k3s-config}"
LOCAL_PORT="${ALERTMANAGER_LOCAL_PORT:-19093}"
ALERT_SECONDS="${GADA_TEST_ALERT_SECONDS:-180}"

usage() {
  cat <<'EOF'
Usage: stage-incident-test.sh --confirm-test-page

Sends one synthetic critical alert through Alertmanager. The configured
critical route sends it to Slack and incidents.io; this can page on-call.
The alert expires automatically after GADA_TEST_ALERT_SECONDS (default 180).
The script requires typing the exact confirmation phrase.
EOF
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

[[ "${1:-}" == "--help" || "${1:-}" == "-h" ]] && { usage; exit 0; }
[[ "$#" == 1 && "$1" == "--confirm-test-page" ]] || { usage >&2; exit 2; }
[[ "$LOCAL_PORT" =~ ^[0-9]+$ ]] && (( LOCAL_PORT >= 1024 && LOCAL_PORT <= 65535 )) \
  || die "ALERTMANAGER_LOCAL_PORT must be between 1024 and 65535."
[[ "$ALERT_SECONDS" =~ ^[0-9]+$ ]] && (( ALERT_SECONDS >= 120 && ALERT_SECONDS <= 600 )) \
  || die "GADA_TEST_ALERT_SECONDS must be between 120 and 600."
command -v kubectl >/dev/null || die "kubectl is required."
command -v curl >/dev/null || die "curl is required."
[[ "$(kubectl config current-context)" == "$CONTEXT" ]] \
  || die "Switch kubectl to context '$CONTEXT' before sending a test page."

for secret in alertmanager-slack alertmanager-incidents-io; do
  kubectl --context "$CONTEXT" -n "$NAMESPACE" get secret "$secret" >/dev/null \
    || die "Required Alertmanager secret '$secret' is missing."
done
kubectl --context "$CONTEXT" -n "$NAMESPACE" get service "$SERVICE" >/dev/null

read -r -p "This sends a TEST CRITICAL PAGE to Slack and incidents.io. Type SEND TEST PAGE TO GADA ON-CALL: " confirm
[[ "$confirm" == "SEND TEST PAGE TO GADA ON-CALL" ]] || die "Confirmation did not match; no alert was sent."

if (echo > "/dev/tcp/127.0.0.1/$LOCAL_PORT") 2>/dev/null; then
  die "Local port $LOCAL_PORT is already in use; choose another ALERTMANAGER_LOCAL_PORT."
fi

PF_LOG="$(mktemp)"
PF_PID=""
cleanup() {
  if [[ -n "$PF_PID" ]]; then
    kill "$PF_PID" 2>/dev/null || true
    wait "$PF_PID" 2>/dev/null || true
  fi
  rm -f -- "$PF_LOG"
}
trap cleanup EXIT

kubectl --context "$CONTEXT" -n "$NAMESPACE" port-forward --address 127.0.0.1 \
  "service/$SERVICE" "$LOCAL_PORT:9093" > "$PF_LOG" 2>&1 &
PF_PID=$!
ready=0
for _ in $(seq 1 30); do
  if curl -fsS --max-time 2 "http://127.0.0.1:$LOCAL_PORT/-/ready" >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 1
done
[[ "$ready" == 1 ]] || { cat "$PF_LOG" >&2; die "Alertmanager port-forward did not become ready."; }

TEST_ID="$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')"
STARTS_AT="$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
ENDS_AT="$(date -u -d "+$ALERT_SECONDS seconds" +'%Y-%m-%dT%H:%M:%SZ')"
payload="$(printf '[{"labels":{"alertname":"GadaManualStagePageTest","severity":"critical","namespace":"gada-stage","source":"manual-stage-test","test_id":"%s"},"annotations":{"summary":"Manual Gada stage incident-routing test","description":"Synthetic test alert only; no customer impact.","runbook_url":"https://github.com/msrajput8894/Gada-Electronics-DevOps"},"startsAt":"%s","endsAt":"%s"}]' "$TEST_ID" "$STARTS_AT" "$ENDS_AT")"

curl -fsS --max-time 15 -X POST \
  -H 'Content-Type: application/json' \
  --data-binary "$payload" \
  "http://127.0.0.1:$LOCAL_PORT/api/v2/alerts"
printf 'Submitted synthetic critical alert test_id=%s; it expires in %ss.\n' "$TEST_ID" "$ALERT_SECONDS"
