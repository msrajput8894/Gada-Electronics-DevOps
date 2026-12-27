#!/usr/bin/env bash
# =============================================================================
# gada-destroy.sh - stop everything and delete the server. Run it at the end of every session.
#
# Run in Git Bash (or use the "Gada - Destroy" desktop shortcut):
#   bash /e/DevOps/Projects/gada-electronics/infra/envs/k3s/gada-destroy.sh
# Options:  --yes            do not ask for confirmation
#           --shutdown-wsl   shut down all WSL distributions after destroy
#
# What it does:
#   1. Stops the port-forwards.
#   2. terraform destroy in infra/envs/k3s ONLY. The backup bucket lives in infra/envs/backups and is not touched.
#   3. Checks with the AWS CLI that no EC2 instance is left (and tells you about orphaned volumes / IPs).
#   4. Removes the kubeconfig copies and stale generated credentials; WSL shutdown is opt-in.
# Everything on the server is lost: Prometheus data, traces, and any data not yet backed up.
# =============================================================================
set -Eeuo pipefail
umask 077
export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'

ASSUME_YES=0; SHUTDOWN_WSL=0
for arg in "$@"; do
  case "$arg" in
    --yes) ASSUME_YES=1 ;;
    --shutdown-wsl) SHUTDOWN_WSL=1 ;;
    -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
    *) echo "Unknown option: $arg"; exit 2 ;;
  esac
done

DISTRO="${GADA_DISTRO:-Ubuntu-22.04}"
ROOT="${GADA_ROOT:-/e/DevOps/Projects/gada-electronics/infra/envs/k3s}"
WORK="${GADA_WORK:-/e/DevOps/Projects/.gada}"
REGION="${GADA_REGION:-ap-south-1}"

to_wsl() { printf '%s' "$1" | sed -E 's#^/([a-zA-Z])/#/mnt/\L\1/#'; }
WORK_WSL="$(to_wsl "$WORK")"
mkdir -p "$WORK/logs" "$WORK/wsl"
chmod 700 "$WORK" "$WORK/logs" "$WORK/wsl"
LOG="$WORK/logs/destroy-$(date +%Y%m%d-%H%M%S).log"
: >> "$LOG"
chmod 600 "$LOG"
exec > >(tee -a "$LOG") 2>&1

say()  { printf '\n[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
warn() { printf '[%s] WARNING: %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die()  { printf '\n[%s] ERROR: %s\n' "$(date +%H:%M:%S)" "$*" >&2; exit 1; }

for tool in terraform aws; do command -v "$tool" >/dev/null 2>&1 || die "Missing in Git Bash: $tool"; done
[[ -d "$ROOT" ]] || die "Folder not found: $ROOT"
cd "$ROOT"
aws sts get-caller-identity >/dev/null 2>&1 || die "AWS credentials are not working (aws sts get-caller-identity failed)."
terraform init -input=false -no-color >/dev/null

say "This will DELETE the Gada server and everything on it (terraform folder: $ROOT)."
echo "AWS account: $(aws sts get-caller-identity --query Account --output text); region: $REGION"
resources="$(terraform state list 2>/dev/null | wc -l | tr -d ' ' || true)"
echo "Terraform currently tracks ${resources:-0} resources in this folder."
if [[ "$ASSUME_YES" != 1 ]]; then
  read -r -p 'Type "destroy" to continue: ' answer || answer=""
  [[ "$answer" == "destroy" ]] || { echo "Cancelled. Nothing was changed."; exit 0; }
fi

say "Step 1/4  Stopping the port-forwards"
if [[ -f "$WORK/wsl/stop-portforwards.sh" ]]; then
  wsl.exe -d "$DISTRO" --exec bash --login "$WORK_WSL/wsl/stop-portforwards.sh" "$WORK_WSL" < /dev/null \
    || warn "Could not stop the Gada-owned port-forward supervisor."
else
  echo "No Gada-owned port-forward supervisor was found; leaving unrelated port-forwards alone."
fi

say "Step 2/4  terraform destroy"
DESTROY_RC=0
terraform destroy -input=false -auto-approve -no-color || DESTROY_RC=$?
[[ "$DESTROY_RC" == 0 ]] || warn "terraform destroy failed (exit $DESTROY_RC). Checking AWS anyway."

say "Step 3/4  Checking AWS: no instance may be left"
left=""
for attempt in 1 2 3 4 5; do
  left="$(aws ec2 describe-instances --region "$REGION" \
    --query "Reservations[].Instances[?State.Name!='terminated'].InstanceId" --output text 2>&1 | tr -s '[:space:]' ' ' | sed 's/^ *//; s/ *$//')"
  [[ -z "$left" ]] && break
  echo "  still listed: $left (attempt $attempt/5)"; sleep 10
done
if [[ -n "$left" ]]; then
  printf '\n!!!! AN EC2 INSTANCE IS STILL PRESENT (or the AWS check failed): %s\n' "$left" >&2
  printf '!!!! It is costing money. Run: terraform destroy   or check the AWS console (region %s).\n' "$REGION" >&2
  exit 2
fi
echo "  OK: no EC2 instance is left in $REGION."
vols="$(aws ec2 describe-volumes --region "$REGION" --filters Name=status,Values=available --query 'Volumes[].VolumeId' --output text 2>/dev/null | tr -s '[:space:]' ' ' || true)"
eips="$(aws ec2 describe-addresses --region "$REGION" --query 'Addresses[?AssociationId==null].PublicIp' --output text 2>/dev/null | tr -s '[:space:]' ' ' || true)"
[[ -z "${vols// /}" ]] || warn "Unattached EBS volumes exist (they cost a little): $vols"
[[ -z "${eips// /}" ]] || warn "Unassociated Elastic IPs exist (they cost a little): $eips"

say "Step 4/4  Cleaning up this PC"
rm -f "$HOME/.kube/k3s-config" "$WORK/k3s-config" "$WORK/credentials.txt"
cat > "$WORK/wsl/cleanup.sh" <<'EOF'
rm -f "$HOME/.kube/k3s-config" "$HOME"/.kube/k3s-config.*
rm -f "$HOME/.config/gada/infra-credentials.txt"
echo "removed the WSL kubeconfig"
EOF
wsl.exe -d "$DISTRO" --exec bash --login "$WORK_WSL/wsl/cleanup.sh" < /dev/null || true
if command -v docker >/dev/null 2>&1; then
  names="$(docker ps -a --format '{{.Names}}' 2>/dev/null || true)"
  if grep -qx 'gada-mongo' <<<"$names"; then
    docker stop gada-mongo >/dev/null 2>&1 || true
    docker rm gada-mongo >/dev/null 2>&1 || true
    echo "removed the local gada-mongo container"
  fi
  rm -f "$WORK/wsl/cleanup.sh"
fi

echo
echo "Done. The server is destroyed and AWS shows no instances. Log: $LOG"
if [[ "$SHUTDOWN_WSL" == 1 ]]; then
  echo "Shutting WSL down now (this closes all WSL terminals)."
  wsl.exe --shutdown || true
else
  echo "WSL left running. Pass --shutdown-wsl only if you intend to close all WSL terminals."
fi
[[ "$DESTROY_RC" == 0 ]] || exit "$DESTROY_RC"
