#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

CONTEXT=default
APP_NAMESPACE=gada-stage
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/k3s-config}"
LOCAL_PORT="${TEMPO_LOCAL_PORT:-13200}"

usage() {
  cat <<'EOF'
Usage: stage-otel-smoke-test.sh

Sends one traced /health request to the stage ingress and verifies that the
trace reaches Tempo. It does not change Kubernetes resources or create an
incident.
EOF
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

[[ "${1:-}" == "--help" || "${1:-}" == "-h" ]] && { usage; exit 0; }
[[ "$#" == 0 ]] || { usage >&2; exit 2; }
[[ "$LOCAL_PORT" =~ ^[0-9]+$ ]] && (( LOCAL_PORT >= 1024 && LOCAL_PORT <= 65535 )) \
  || die "TEMPO_LOCAL_PORT must be between 1024 and 65535."
for tool in kubectl curl; do
  command -v "$tool" >/dev/null || die "$tool is required."
done
[[ "$(kubectl config current-context)" == "$CONTEXT" ]] \
  || die "Switch kubectl to context '$CONTEXT' before running the stage smoke test."

HOST="$(kubectl --context "$CONTEXT" -n "$APP_NAMESPACE" get ingress \
  -o jsonpath='{.items[0].spec.rules[0].host}')"
[[ "$HOST" == stage.* ]] || die "Expected a stage ingress host, got '${HOST:-none}'."
kubectl --context "$CONTEXT" -n monitoring get service tempo >/dev/null

if (echo > "/dev/tcp/127.0.0.1/$LOCAL_PORT") 2>/dev/null; then
  die "Local port $LOCAL_PORT is already in use; choose another TEMPO_LOCAL_PORT."
fi

TMP_DIR="$(mktemp -d)"
chmod 700 "$TMP_DIR"
PF_LOG="$TMP_DIR/port-forward.log"
TRACE_FILE="$TMP_DIR/trace.json"
PF_PID=""
cleanup() {
  if [[ -n "$PF_PID" ]]; then
    kill "$PF_PID" 2>/dev/null || true
    wait "$PF_PID" 2>/dev/null || true
  fi
  rm -rf -- "$TMP_DIR"
}
trap cleanup EXIT

kubectl --context "$CONTEXT" -n monitoring port-forward --address 127.0.0.1 \
  service/tempo "$LOCAL_PORT:3200" > "$PF_LOG" 2>&1 &
PF_PID=$!
ready=0
for _ in $(seq 1 30); do
  if curl -fsS --max-time 2 "http://127.0.0.1:$LOCAL_PORT/ready" >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 1
done
[[ "$ready" == 1 ]] || { cat "$PF_LOG" >&2; die "Tempo port-forward did not become ready."; }

TRACE_ID="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
SPAN_ID="$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
TRACEPARENT="00-$TRACE_ID-$SPAN_ID-01"
curl -fsS --max-time 15 -H "traceparent: $TRACEPARENT" \
  -o "$TMP_DIR/health.json" "http://$HOST/health"
grep -q '"status":"ok"' "$TMP_DIR/health.json" \
  || die "Stage /health did not return the expected healthy response."

found=0
for _ in $(seq 1 30); do
  status="$(curl -sS --max-time 5 -o "$TRACE_FILE" -w '%{http_code}' \
    "http://127.0.0.1:$LOCAL_PORT/api/traces/$TRACE_ID" 2>/dev/null || true)"
  if [[ "$status" == 200 ]] && grep -qi "$TRACE_ID" "$TRACE_FILE"; then
    found=1
    break
  fi
  sleep 2
done
[[ "$found" == 1 ]] || die "Trace $TRACE_ID was not found in Tempo within 60 seconds."
printf 'Stage /health succeeded and trace %s is present in Tempo.\n' "$TRACE_ID"
