#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

CONTEXT=default
NAMESPACE=gada-stage
APP=gada-app
ARGO_APP=gada-stage
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/k3s-config}"
DURATION_SECONDS="${GADA_STAGE_OUTAGE_SECONDS:-540}"

usage() {
  cat <<'EOF'
Usage:
  stage-fault-injection.sh --confirm-stage-outage
  stage-fault-injection.sh --recover <recovery-directory>

Temporarily pauses Argo CD auto-sync, removes the stage HPA, and scales the
stage Rollout to zero for at least 9 minutes. This is disruptive and requires
typing the confirmation phrase. The script restores the saved HPA, replica
count, and Argo CD auto-sync on exit. Keep the terminal open.

The outage is intended to make the non-production synthetic journey alert.
It does not create an incidents.io page; use stage-incident-test.sh for that.
EOF
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

require_context() {
  local current
  current="$(kubectl config current-context)"
  [[ "$current" == "$CONTEXT" ]] || die "Current context is '$current'; switch to '$CONTEXT' first."
}

wait_healthy() {
  local deadline=$((SECONDS + 300))
  local phase sync health
  while (( SECONDS < deadline )); do
    phase="$(kubectl --context "$CONTEXT" -n "$NAMESPACE" get rollout "$APP" \
      -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    sync="$(kubectl --context "$CONTEXT" -n argocd get application "$ARGO_APP" \
      -o jsonpath='{.status.sync.status}' 2>/dev/null || true)"
    health="$(kubectl --context "$CONTEXT" -n argocd get application "$ARGO_APP" \
      -o jsonpath='{.status.health.status}' 2>/dev/null || true)"
    if [[ "$phase" == Healthy && "$sync" == Synced && "$health" == Healthy ]]; then
      return 0
    fi
    sleep 5
  done
  return 1
}

restore_from_dir() {
  local recovery_dir="$1"
  local replicas
  [[ "$recovery_dir" == "$HOME"/.cache/gada-stage-outage.* ]] \
    || die "Recovery directory must be under ~/.cache/gada-stage-outage.*"
  [[ -f "$recovery_dir/hpa.json" && ! -L "$recovery_dir/hpa.json" ]] \
    || die "Missing recovery HPA manifest in $recovery_dir"
  [[ -f "$recovery_dir/app-restore.json" && ! -L "$recovery_dir/app-restore.json" ]] \
    || die "Missing Argo CD restore patch in $recovery_dir"
  [[ -f "$recovery_dir/replicas" && ! -L "$recovery_dir/replicas" ]] \
    || die "Missing saved replica count in $recovery_dir"

  replicas="$(cat "$recovery_dir/replicas")"
  [[ "$replicas" =~ ^[1-9][0-9]*$ ]] || die "Invalid saved replica count."
  echo "Restoring stage replicas, HPA, and Argo CD auto-sync..."
  kubectl --context "$CONTEXT" -n "$NAMESPACE" scale "rollout/$APP" --replicas="$replicas" || return 1
  kubectl --context "$CONTEXT" -n "$NAMESPACE" apply -f "$recovery_dir/hpa.json" || return 1
  kubectl --context "$CONTEXT" -n argocd patch application "$ARGO_APP" \
    --type=json --patch-file="$recovery_dir/app-restore.json" || return 1
  kubectl --context "$CONTEXT" -n argocd annotate application "$ARGO_APP" \
    argocd.argoproj.io/refresh=hard --overwrite >/dev/null || return 1
  wait_healthy || {
    echo "Restore commands ran, but the stage Rollout and Argo CD app did not become Healthy/Synced." >&2
    return 1
  }
  echo "Stage Rollout and Argo CD are Healthy/Synced again."
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  usage
  exit 0
fi

if [[ "${1:-}" == "--recover" ]]; then
  [[ "$#" == 2 ]] || { usage >&2; exit 2; }
  command -v kubectl >/dev/null || die "kubectl is required."
  require_context
  restore_from_dir "$2" || die "Recovery is incomplete; inspect the cluster and recovery directory."
  rm -rf -- "$2"
  exit 0
fi

[[ "$#" == 1 && "$1" == "--confirm-stage-outage" ]] || { usage >&2; exit 2; }
[[ "$DURATION_SECONDS" =~ ^[0-9]+$ ]] \
  && (( DURATION_SECONDS >= 540 && DURATION_SECONDS <= 900 )) \
  || die "GADA_STAGE_OUTAGE_SECONDS must be between 540 and 900."
for tool in kubectl python3; do
  command -v "$tool" >/dev/null || die "$tool is required."
done
require_context
kubectl --context "$CONTEXT" get namespace "$NAMESPACE" >/dev/null

APP_JSON="$(mktemp)"
HPA_JSON="$(mktemp)"
ROLLOUT_JSON="$(mktemp)"
RECOVERY_DIR=""
RESTORE_REQUIRED=0
RESTORE_OK=1

cleanup() {
  local exit_code=$?
  trap - EXIT INT TERM
  if [[ "$RESTORE_REQUIRED" == 1 ]]; then
    if restore_from_dir "$RECOVERY_DIR"; then
      RESTORE_REQUIRED=0
    else
      RESTORE_OK=0
      printf 'RESTORE FAILED. Recovery data is preserved at: %s\n' "$RECOVERY_DIR" >&2
      printf 'Recover with: bash %s --recover %s\n' "$0" "$RECOVERY_DIR" >&2
    fi
  fi
  rm -f -- "$APP_JSON" "$HPA_JSON" "$ROLLOUT_JSON"
  if [[ -n "$RECOVERY_DIR" && "$RESTORE_OK" == 1 ]]; then
    rm -rf -- "$RECOVERY_DIR"
  fi
  if [[ "$RESTORE_OK" == 0 && "$exit_code" == 0 ]]; then exit_code=1; fi
  exit "$exit_code"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

kubectl --context "$CONTEXT" -n argocd get application "$ARGO_APP" -o json > "$APP_JSON"
kubectl --context "$CONTEXT" -n "$NAMESPACE" get hpa "$APP" -o json > "$HPA_JSON"
kubectl --context "$CONTEXT" -n "$NAMESPACE" get rollout "$APP" -o json > "$ROLLOUT_JSON"

CACHE_DIR="$HOME/.cache"
mkdir -p "$CACHE_DIR"
chmod 700 "$CACHE_DIR"
RECOVERY_DIR="$(mktemp -d "$CACHE_DIR/gada-stage-outage.XXXXXX")"
chmod 700 "$RECOVERY_DIR"

python3 - "$APP_JSON" "$HPA_JSON" "$ROLLOUT_JSON" "$RECOVERY_DIR" <<'PY'
import json
import pathlib
import sys

app_path, hpa_path, rollout_path, recovery_dir = map(pathlib.Path, sys.argv[1:])
app = json.loads(app_path.read_text())
hpa = json.loads(hpa_path.read_text())
rollout = json.loads(rollout_path.read_text())

sync = app.get("status", {}).get("sync", {}).get("status")
health = app.get("status", {}).get("health", {}).get("status")
automated = app.get("spec", {}).get("syncPolicy", {}).get("automated")
if sync != "Synced" or health != "Healthy" or not isinstance(automated, dict):
    raise SystemExit("Refusing outage: gada-stage must be Synced/Healthy with automated sync enabled.")
if rollout.get("status", {}).get("phase") != "Healthy":
    raise SystemExit("Refusing outage: the gada-stage Rollout is not Healthy.")

spec = hpa.get("spec", {})
target = spec.get("scaleTargetRef", {})
if target.get("kind") != "Rollout" or target.get("name") != "gada-app":
    raise SystemExit("Refusing outage: gada-app HPA does not target the expected Rollout.")
if int(spec.get("minReplicas", 1)) < 1:
    raise SystemExit("Refusing outage: unexpected HPA minReplicas.")

replicas = hpa.get("status", {}).get("desiredReplicas") or spec.get("minReplicas")
if not isinstance(replicas, int) or replicas < 1:
    raise SystemExit("Refusing outage: could not determine a positive stage replica count.")

hpa_manifest = {
    "apiVersion": hpa["apiVersion"],
    "kind": hpa["kind"],
    "metadata": {"name": hpa["metadata"]["name"], "namespace": hpa["metadata"]["namespace"]},
    "spec": spec,
}
(recovery_dir / "hpa.json").write_text(json.dumps(hpa_manifest))
(recovery_dir / "app-restore.json").write_text(json.dumps([
    {"op": "add", "path": "/spec/syncPolicy/automated", "value": automated},
]))
(recovery_dir / "replicas").write_text(f"{replicas}\n")
PY
chmod 600 "$RECOVERY_DIR/hpa.json" "$RECOVERY_DIR/app-restore.json" "$RECOVERY_DIR/replicas"

read -r -p "This will take gada-stage offline for ${DURATION_SECONDS}s. Type STOP ONLY GADA-STAGE: " confirm
[[ "$confirm" == "STOP ONLY GADA-STAGE" ]] || die "Confirmation did not match; no cluster changes were made."

echo "Recovery data: $RECOVERY_DIR"
echo "Pausing Argo auto-sync and the stage HPA, then scaling only gada-stage/gada-app to zero."
RESTORE_REQUIRED=1
kubectl --context "$CONTEXT" -n argocd patch application "$ARGO_APP" \
  --type=merge -p '{"spec":{"syncPolicy":{"automated":null}}}'
kubectl --context "$CONTEXT" -n "$NAMESPACE" delete hpa "$APP" --wait=true
kubectl --context "$CONTEXT" -n "$NAMESPACE" scale "rollout/$APP" --replicas=0

zero=0
for _ in $(seq 1 90); do
  replicas="$(kubectl --context "$CONTEXT" -n "$NAMESPACE" get rollout "$APP" \
    -o jsonpath='{.status.replicas}' 2>/dev/null || true)"
  available="$(kubectl --context "$CONTEXT" -n "$NAMESPACE" get rollout "$APP" \
    -o jsonpath='{.status.availableReplicas}' 2>/dev/null || true)"
  if [[ "${replicas:-0}" == 0 && "${available:-0}" == 0 ]]; then
    zero=1
    break
  fi
  sleep 2
done
[[ "$zero" == 1 ]] || die "Stage replicas did not reach zero within 3 minutes."

echo "gada-stage is at zero replicas. Leaving it down for ${DURATION_SECONDS}s so synthetic alert rules can fire."
sleep "$DURATION_SECONDS"
echo "Outage window complete; restoring the stage app now."
