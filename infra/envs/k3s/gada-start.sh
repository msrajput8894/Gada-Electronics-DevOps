#!/usr/bin/env bash
# =============================================================================
# gada-start.sh - start a Gada Electronics session with one command.
#
# Run in Git Bash (or use the "Gada - Start" desktop shortcut):
#   bash /e/DevOps/Projects/gada-electronics/infra/envs/k3s/gada-start.sh
# Options:  --no-open   do not open the browser pages
#           --yes       skip the explicit billable-resource confirmation
#
# What it does, in order:
#   1. Checks this PC, WSL, your secret files and Git BEFORE creating (and paying for) a server.
#   2. Sets admin_cidr to your current IP and runs terraform apply.
#   3. Fetches the kubeconfig and bootstraps the platform from Git (skipped if already done).
#   4. WAITS until every Argo CD application is Synced + Healthy and every environment answers /health.
#   5. Starts Grafana / Prometheus / Alertmanager / Argo CD port-forwards that stay alive (and restart
#      themselves if a pod restarts) for as long as this window is open.
#   6. Opens only the pages that answer, saves credentials inside WSL, prints a summary.
#
# Idempotent: running it again on a server that is already up skips terraform work and bootstrap
# and just brings the port-forwards and browser pages back.
# =============================================================================
set -Eeuo pipefail
umask 077
# Git Bash must not rewrite arguments such as /mnt/e/... or /c into Windows paths.
export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'

OPEN_BROWSER=1
SKIP_CONFIRMATION=0
for arg in "$@"; do
  case "$arg" in
    --no-open) OPEN_BROWSER=0 ;;
    --yes) SKIP_CONFIRMATION=1 ;;
    -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
    *) echo "Unknown option: $arg (supported: --no-open, --yes)"; exit 2 ;;
  esac
done

# ---- settings (override with environment variables if a path ever changes) ----
DISTRO="${GADA_DISTRO:-Ubuntu-22.04}"
ROOT="${GADA_ROOT:-/e/DevOps/Projects/gada-electronics/infra/envs/k3s}"
CONFIG_WSL="${GADA_CONFIG_WSL:-/mnt/e/DevOps/Projects/Gada-Electronics-Config}"
WORK="${GADA_WORK:-/e/DevOps/Projects/.gada}"      # logs and helper scripts, outside the repositories
APPS_TIMEOUT="${GADA_APPS_TIMEOUT:-1500}"          # seconds to wait for Argo CD apps
HTTP_TIMEOUT="${GADA_HTTP_TIMEOUT:-600}"           # seconds to wait for each URL
EXPECTED_APPS="${GADA_EXPECTED_APPS:-11}"          # monitoring alerts dashboards loki alloy tracing synthetic rollouts + 3 envs
ALLOW_NO_PAGING="${GADA_ALLOW_NO_PAGING:-0}"       # 1 = continue even if the incident.io files are missing
ENVS=(stage preprod prod)

to_wsl() { printf '%s' "$1" | sed -E 's#^/([a-zA-Z])/#/mnt/\L\1/#'; }
WORK_WSL="$(to_wsl "$WORK")"

mkdir -p "$WORK/logs" "$WORK/wsl"
chmod 700 "$WORK" "$WORK/logs" "$WORK/wsl"
LOG="$WORK/logs/start-$(date +%Y%m%d-%H%M%S).log"
: >> "$LOG"
chmod 600 "$LOG"
exec > >(tee -a "$LOG") 2>&1

T0=$(date +%s)
MARKS=()
mark()  { MARKS+=("$(printf '%-42s %4ss' "$1" "$(( $(date +%s) - T0 ))")"); }
say()   { printf '\n[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
warn()  { printf '[%s] WARNING: %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die()   { printf '\n[%s] ERROR: %s\n' "$(date +%H:%M:%S)" "$*" >&2; exit 1; }
trap 'echo "ERROR: the script stopped at line $LINENO. Full log: $LOG" >&2' ERR

PF_PID=""
stop_forwards() {
  if [[ -f "$WORK/wsl/stop-portforwards.sh" ]]; then
    wsl_run stop-portforwards.sh "$WORK_WSL" >/dev/null 2>&1 || warn "Could not stop the Gada-owned port-forward supervisor."
  fi
  if [[ -n "$PF_PID" ]]; then
    kill "$PF_PID" >/dev/null 2>&1 || true
    wait "$PF_PID" >/dev/null 2>&1 || true
    PF_PID=""
  fi
}
trap 'stop_forwards' EXIT
trap 'echo; echo "Interrupted."; exit 130' INT TERM

# --- WSL helpers ---------------------------------------------------------------
# The WSL-side steps are written to files and run as "bash <file>". They are NOT piped over stdin:
# a command such as ssh inside "bash -s" would swallow the rest of the script (that was the bug in
# the first version, and why bootstrap never ran).
put() { cat > "$WORK/wsl/$1"; }
wsl_run() {  # wsl_run <helper-file> [args...]
  local name="$1"; shift
  wsl.exe -d "$DISTRO" --exec bash --login "$WORK_WSL/wsl/$name" "$@" < /dev/null
}

write_helpers() {
put preflight.sh <<'EOF'
set -Eeuo pipefail
CONFIG="$1"; ALLOW_NO_PAGING="${2:-0}"
bad=0
need() { command -v "$1" >/dev/null 2>&1 || { echo "  missing in WSL: $1"; bad=1; }; }
for t in kubectl ssh git openssl curl; do need "$t"; done
[[ -d "$CONFIG/.git" ]] || { echo "  config repo not found: $CONFIG"; bad=1; }
key="$HOME/.ssh/gada-key.pem"
if [[ -f "$key" ]]; then
  perm=$(stat -c %a "$key")
  [[ "$perm" == 600 || "$perm" == 400 ]] || { echo "  ~/.ssh/gada-key.pem has mode $perm; run: chmod 600 ~/.ssh/gada-key.pem"; bad=1; }
else
  echo "  missing ~/.ssh/gada-key.pem"; bad=1
fi
[[ -s "$HOME/.config/gada/slack-webhook" ]] || { echo "  missing or empty ~/.config/gada/slack-webhook"; bad=1; }
for f in incidents-io-url incidents-io-token; do
  if [[ ! -s "$HOME/.config/gada/$f" ]]; then
    echo "  missing or empty ~/.config/gada/$f (incident.io paging)"
    [[ "$ALLOW_NO_PAGING" == 1 ]] || bad=1
  fi
done
if [[ -d "$CONFIG/.git" ]]; then
  git -C "$CONFIG" fetch -q origin main || { echo "  cannot fetch the config repo (network?)"; bad=1; }
  if [[ -n "$(git -C "$CONFIG" status --porcelain --untracked-files=all)" ]]; then
    echo "  the config repo has uncommitted changes; commit or stash them first"; bad=1
  fi
  if [[ "$(git -C "$CONFIG" branch --show-current)" != main ]]; then
    echo "  the config repo must be on main before the start script can update it"; bad=1
  fi
  secrets_script=$(git -C "$CONFIG" show origin/main:scripts/create-secrets.sh 2>/dev/null || true)
  if ! grep -q 'alertmanager-incidents-io' <<<"$secrets_script"; then
    echo "  origin/main scripts/create-secrets.sh does not create alertmanager-incidents-io yet."
    echo "  Alertmanager mounts that secret, so a fresh server would hang. Merge the secrets patch first."
    bad=1
  fi
fi
[[ "$bad" == 0 ]] || exit 1
echo "WSL preflight OK"
EOF

put kubeconfig.sh <<'EOF'
set -Eeuo pipefail
IP="$1"; OUT="$2/k3s-config"
export KUBECONFIG="$HOME/.kube/k3s-config"
mkdir -p "$HOME/.kube"
tmp=$(mktemp "$HOME/.kube/k3s-config.XXXXXX"); err=$(mktemp)
trap 'rm -f "$tmp" "$err"' EXIT
ok=0
for i in $(seq 1 60); do
  if ssh -n -o BatchMode=yes -o ConnectTimeout=6 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
       -o LogLevel=ERROR -i "$HOME/.ssh/gada-key.pem" "ubuntu@$IP" 'sudo cat /etc/rancher/k3s/k3s.yaml' >"$tmp" 2>"$err" \
     && grep -q 'apiVersion:' "$tmp"; then ok=1; break; fi
  if grep -q 'Permission denied' "$err"; then echo "  SSH key was rejected: $(head -1 "$err")"; exit 1; fi
  echo "  waiting for SSH + k3s on $IP ($i/60)"
  [[ "$i" == 12 ]] && echo "  still no SSH after 2 minutes: check admin_cidr (your IP may have changed) and the security group"
  sleep 10
done
[[ "$ok" == 1 ]] || { echo "  SSH / k3s never answered on $IP"; exit 1; }
sed "s/127\.0\.0\.1/$IP/g" "$tmp" > "$KUBECONFIG"
chmod 600 "$KUBECONFIG"
# The API can respond before K3s has registered its node. In that case,
# `kubectl get nodes` exits successfully with an empty list, but `kubectl wait
# --all` fails with "no matching resources found". Wait for an actual Ready node.
node_ready=0
for i in $(seq 1 60); do
  node_status="$(kubectl get nodes -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null || true)"
  if grep -qx 'True' <<<"$node_status"; then
    node_ready=1
    break
  fi

  echo "  waiting for a registered Ready Kubernetes node ($i/60)"
  if [[ "$i" == 12 ]]; then
    echo "  Kubernetes API is reachable, but no node is Ready yet."
  fi
  sleep 5
done

if [[ "$node_ready" != 1 ]]; then
  echo "  ERROR: no Kubernetes node became Ready within 5 minutes."
  kubectl get nodes -o wide || true
  kubectl get pods -A || true
  exit 1
fi

kubectl wait --for=condition=Ready node --all --timeout=60s
kubectl get nodes -o wide
cp "$KUBECONFIG" "$OUT"
EOF

put has-platform.sh <<'EOF'
set -Eeuo pipefail
export KUBECONFIG="$HOME/.kube/k3s-config"
n=$(kubectl -n argocd get applications --no-headers 2>/dev/null | wc -l || true)
[[ "${n:-0}" -ge "$1" ]]
EOF

put bootstrap.sh <<'EOF'
set -Eeuo pipefail
IP="$1"; CONFIG="$2"
export KUBECONFIG="$HOME/.kube/k3s-config"
cd "$CONFIG"
[[ "$(git branch --show-current)" == main ]] || { echo "The config repository must be on main"; exit 1; }
git pull --ff-only
[[ -f scripts/bootstrap.sh ]] || { echo "scripts/bootstrap.sh missing in $CONFIG"; exit 1; }
bash ./scripts/bootstrap.sh "$IP"
EOF

put wait-apps.sh <<'EOF'
set -Eeuo pipefail
export KUBECONFIG="$HOME/.kube/k3s-config"
timeout="$1"; expected="$2"
end=$(( $(date +%s) + timeout )); last=""
while :; do
  out=$(kubectl -n argocd get applications -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.status.sync.status}{"|"}{.status.health.status}{"\n"}{end}' 2>/dev/null || true)
  total=$(grep -c '|' <<<"$out" || true)
  notready=$(grep '|' <<<"$out" | grep -v '|Synced|Healthy$' | awk -F'|' '{printf "%s(%s/%s) ", $1, $2, $3}' || true)
  if [[ "${total:-0}" -ge "$expected" && -z "$notready" ]]; then
    echo "  all $total Argo CD applications are Synced and Healthy"; exit 0
  fi
  msg="  ${total:-0}/$expected applications seen; not ready: ${notready:-none yet}"
  [[ "$msg" == "$last" ]] || { echo "$msg"; last="$msg"; }
  if [[ $(date +%s) -ge $end ]]; then
    echo "  TIMED OUT after ${timeout}s waiting for Argo CD applications"; exit 1
  fi
  sleep 15
done
EOF

put diag.sh <<'EOF'
export KUBECONFIG="$HOME/.kube/k3s-config"
echo "--- ingresses (the host must be <env>.<server IP>.nip.io)"; kubectl get ingress -A 2>&1 | head -20
echo "--- pods that are not Running/Completed"; kubectl get pods -A 2>&1 | grep -v -E 'Running|Completed' | head -30
for ns in "$@"; do echo "--- $ns"; kubectl -n "$ns" get rollout,deploy,pods 2>&1 | head -20; done
true
EOF

put stop-portforwards.sh <<'EOF'
set -Eeuo pipefail
WORK_DIR="$1"
PID_FILE="$WORK_DIR/logs/portforwards.pid"
[[ -s "$PID_FILE" ]] || exit 0
pid="$(cat "$PID_FILE")"
[[ "$pid" =~ ^[0-9]+$ ]] || { rm -f -- "$PID_FILE"; exit 1; }
cmdline=""
if [[ -r "/proc/$pid/cmdline" ]]; then
  cmdline="$(tr '\0' ' ' < "/proc/$pid/cmdline")"
fi
if [[ "$cmdline" == *"$WORK_DIR/wsl/portforwards.sh"* ]]; then
  kill -TERM "$pid" 2>/dev/null || true
  for _ in $(seq 1 10); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
  done
  if kill -0 "$pid" 2>/dev/null; then
    cmdline="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)"
    [[ "$cmdline" == *"$WORK_DIR/wsl/portforwards.sh"* ]] && kill -KILL "$pid" 2>/dev/null || true
  fi
fi
rm -f -- "$PID_FILE"
EOF

put portforwards.sh <<'EOF'
set -Eeuo pipefail
export KUBECONFIG="$HOME/.kube/k3s-config"
WORK_DIR="$1"
LOGDIR="$WORK_DIR/logs"
mkdir -p "$LOGDIR"
PID_FILE="$LOGDIR/portforwards.pid"
printf '%s\n' "$$" > "$PID_FILE"
chmod 600 "$PID_FILE"
CHILDREN=()
cleanup() {
  trap - TERM INT EXIT
  for pid in "${CHILDREN[@]}"; do kill -TERM "$pid" 2>/dev/null || true; done
  for pid in "${CHILDREN[@]}"; do wait "$pid" 2>/dev/null || true; done
  rm -f -- "$PID_FILE"
}
trap cleanup TERM INT EXIT
fwd() {  # name namespace service localport:serviceport  (restarts itself if the pod behind it restarts)
  local name="$1" ns="$2" svc="$3" map="$4"
  local child=""
  worker_cleanup() {
    trap - TERM INT
    if [[ -n "$child" ]]; then
      kill -TERM "$child" 2>/dev/null || true
      wait "$child" 2>/dev/null || true
    fi
    exit 0
  }
  trap worker_cleanup TERM INT
  while :; do
    kubectl -n "$ns" port-forward --address 127.0.0.1 "svc/$svc" "$map" >>"$LOGDIR/pf-$name.log" 2>&1 </dev/null &
    child=$!
    wait "$child" || true
    child=""
    sleep 3 &
    child=$!
    wait "$child" || true
    child=""
  done
}
fwd grafana      monitoring monitoring-grafana                         3000:80 &
CHILDREN+=("$!")
fwd prometheus   monitoring monitoring-kube-prometheus-prometheus      9090:9090 &
CHILDREN+=("$!")
fwd alertmanager monitoring monitoring-kube-prometheus-alertmanager    9093:9093 &
CHILDREN+=("$!")
fwd argocd       argocd     argocd-server                              8080:443 &
CHILDREN+=("$!")
wait
EOF

put creds.sh <<'EOF'
export KUBECONFIG="$HOME/.kube/k3s-config"
umask 077
mkdir -p "$HOME/.config/gada"
chmod 700 "$HOME/.config/gada"
OUT="$HOME/.config/gada/infra-credentials.txt"
get() { kubectl -n "$1" get secret "$2" -o jsonpath="{.data.$3}" 2>/dev/null | base64 -d 2>/dev/null; }
{
  pw=$(get argocd argocd-initial-admin-secret password || true)
  printf 'Argo CD    https://localhost:8080   user: admin   password: %s\n' "${pw:-(not found)}"
  pw=$(get monitoring grafana-admin admin-password || true)
  printf 'Grafana    http://localhost:3000    user: admin   password: %s\n' "${pw:-(not found)}"
  for e in stage preprod prod; do
    pw=$(get "gada-$e" gada-secrets admin-password || true)
    printf 'App admin  %s   user: admin@gada.local   password: %s\n' "$e" "${pw:-(not found)}"
  done
} > "$OUT"
chmod 600 "$OUT"
printf 'Admin credentials saved in WSL at %s (mode 600).\n' "$OUT"
EOF
}

# --- HTTP waiting (runs in Git Bash) -------------------------------------------
http_code() { curl -s -o /dev/null -m 6 -w '%{http_code}' "$@" 2>/dev/null || true; }
wait_url() {  # wait_url <name> <url> <seconds> <ok-regex> [curl options...]
  local name="$1" url="$2" limit="$3" ok="$4"; shift 4
  local end=$(( $(date +%s) + limit )) code last=""
  while :; do
    code="$(http_code "$@" "$url")"
    if [[ "$code" =~ $ok ]]; then printf '  %-13s ready (HTTP %s)\n' "$name" "$code"; return 0; fi
    [[ "$code" == "$last" ]] || { printf '  %-13s waiting (HTTP %s)\n' "$name" "$code"; last="$code"; }
    (( $(date +%s) < end )) || { printf '  %-13s NOT READY after %ss (last HTTP %s)\n' "$name" "$limit" "$code"; return 1; }
    sleep 5
  done
}
wait_many() {  # wait_many <seconds> "<name>;<url>;<ok-regex>;<curl options>" ...   waits in parallel
  local limit="$1"; shift
  local spec name url ok opts d pids=(); d="$(mktemp -d)"
  for spec in "$@"; do
    IFS=';' read -r name url ok opts <<<"$spec"
    # shellcheck disable=SC2086
    ( if wait_url "$name" "$url" "$limit" "$ok" $opts; then : > "$d/ok-$name"; else : > "$d/fail-$name"; fi ) &
    pids+=("$!")
  done
  wait "${pids[@]}"     # only these jobs: a bare "wait" would also wait for the port-forward process
  READY=(); NOTREADY=()
  for spec in "$@"; do
    name="${spec%%;*}"
    if [[ -e "$d/ok-$name" ]]; then READY+=("$name"); else NOTREADY+=("$name"); fi
  done
  rm -rf "$d"
}

# =============================================================================
say "Step 1/7  Checking this PC before creating a server"
for tool in terraform aws curl wsl.exe cmd.exe; do
  command -v "$tool" >/dev/null 2>&1 || die "Missing in Git Bash: $tool"
done
[[ -f "$ROOT/set-admin-cidr.sh" ]] || die "Missing $ROOT/set-admin-cidr.sh"
aws sts get-caller-identity >/dev/null 2>&1 || die "AWS credentials are not working (aws sts get-caller-identity failed). Log in / refresh them first."
distros="$(wsl.exe -l -q 2>/dev/null | tr -d '\0\r' || true)"
grep -qx "$DISTRO" <<<"$distros" || die "WSL distro '$DISTRO' was not found. Installed: $(tr '\n' ' ' <<<"$distros")"
write_helpers
wsl_run preflight.sh "$CONFIG_WSL" "$ALLOW_NO_PAGING" || die "WSL preflight failed (see the lines above). Nothing was created."
mark "checks passed"

say "Step 2/7  Creating the server (admin_cidr + terraform apply)"
cd "$ROOT"
AWS_ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"
echo "AWS account: $AWS_ACCOUNT"
if [[ "$SKIP_CONFIRMATION" != 1 ]]; then
  read -r -p 'This can create billable AWS resources. Type "start" to continue: ' answer || answer=""
  [[ "$answer" == "start" ]] || die "Cancelled. No Terraform apply was run."
fi
bash ./set-admin-cidr.sh
terraform init -input=false -no-color >/dev/null
terraform apply -input=false -auto-approve -no-color
IP="$(terraform output -raw public_ip 2>/dev/null | tr -d '\r\n ')"
[[ "$IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "terraform output 'public_ip' is not an IPv4 address (got: '$IP'). Add a public_ip output."
echo "Server public IP: $IP"
mark "terraform apply done"

say "Step 3/7  Waiting for SSH + Kubernetes, fetching the kubeconfig"
wsl_run kubeconfig.sh "$IP" "$WORK_WSL"
mkdir -p "$HOME/.kube"
cp "$WORK/k3s-config" "$HOME/.kube/k3s-config"      # so kubectl in Git Bash works too
mark "kubernetes node Ready"

say "Step 4/7  Bootstrapping the platform from Git"
if wsl_run has-platform.sh "$EXPECTED_APPS"; then
  echo "The platform is already bootstrapped on this server; skipping bootstrap."
else
  echo "This takes several minutes (Argo CD, monitoring, the three environments)."
  wsl_run bootstrap.sh "$IP" "$CONFIG_WSL"
fi
mark "bootstrap finished"

say "Step 5/7  Waiting until every Argo CD application is Synced and Healthy (up to $((APPS_TIMEOUT/60)) min)"
APPS_OK=1
wsl_run wait-apps.sh "$APPS_TIMEOUT" "$EXPECTED_APPS" || APPS_OK=0
mark "argo apps ready"

say "Step 6/7  Waiting until the three environments answer /health"
APP_SPECS=()
for e in "${ENVS[@]}"; do APP_SPECS+=("$e;http://$e.$IP.nip.io/health;^200\$;"); done
wait_many "$HTTP_TIMEOUT" "${APP_SPECS[@]}"
APPS_READY=("${READY[@]}"); APPS_NOTREADY=("${NOTREADY[@]}")
if [[ ${#APPS_NOTREADY[@]} -gt 0 ]]; then
  warn "Not answering: ${APPS_NOTREADY[*]}"
  echo "  HTTP 404 = Traefik has no route for that host yet (Argo CD has not created the ingress, or the host does not contain $IP)."
  echo "  HTTP 503 = the route exists but no pod is Ready.   HTTP 000 = no connection / DNS (try again in a minute)."
  echo "  Diagnostics from the cluster:"
  nsargs=(); for n in "${APPS_NOTREADY[@]}"; do nsargs+=("gada-$n"); done
  wsl_run diag.sh "${nsargs[@]}" || true
fi
mark "apps answering"

say "Step 7/7  Starting port-forwards (Grafana, Prometheus, Alertmanager, Argo CD)"
stop_forwards
: > "$WORK/logs/portforwards-supervisor.log"
wsl.exe -d "$DISTRO" --exec bash --login "$WORK_WSL/wsl/portforwards.sh" "$WORK_WSL" < /dev/null >> "$WORK/logs/portforwards-supervisor.log" 2>&1 &
PF_PID=$!
sleep 3
wait_many 300 \
  "grafana;http://localhost:3000/api/health;^200\$;" \
  "prometheus;http://localhost:9090/-/ready;^200\$;" \
  "alertmanager;http://localhost:9093/-/ready;^200\$;" \
  "argocd;https://localhost:8080/;^(200|301|302|307)\$;-k"
TOOLS_READY=("${READY[@]}"); TOOLS_NOTREADY=("${NOTREADY[@]}")
if [[ ${#TOOLS_NOTREADY[@]} -gt 0 ]]; then
  warn "Port-forward not answering: ${TOOLS_NOTREADY[*]}"
  echo "  Logs: $WORK/logs/pf-<name>.log   (if the log is empty the forward works inside WSL but Windows cannot reach WSL's localhost: check networkingMode in %UserProfile%\\.wslconfig)"
  tail -n 5 "$WORK"/logs/pf-*.log 2>/dev/null || true
fi
mark "port-forwards answering"

if ! wsl_run creds.sh; then
  warn "Could not retrieve UI credentials; the cluster is still running."
fi

# ---- open only what really works --------------------------------------------
declare -A URL=(
  [grafana]="http://localhost:3000" [prometheus]="http://localhost:9090"
  [alertmanager]="http://localhost:9093" [argocd]="https://localhost:8080"
)
for e in "${ENVS[@]}"; do URL[$e]="http://$e.$IP.nip.io"; done
TO_OPEN=()
for n in "${APPS_READY[@]}" "${TOOLS_READY[@]}"; do TO_OPEN+=("$n"); done
if [[ "$OPEN_BROWSER" == 1 ]]; then
  for n in "${TO_OPEN[@]}"; do cmd.exe /c start "" "${URL[$n]}" >/dev/null 2>&1 || echo "Open manually: ${URL[$n]}"; sleep 1; done
fi

# ---- summary ----------------------------------------------------------------
say "Summary"
printf '  %-13s %-36s %s\n' "NAME" "URL" "STATE"
for n in "${ENVS[@]}" grafana prometheus alertmanager argocd; do
  state="NOT READY"; for r in "${TO_OPEN[@]}"; do [[ "$r" == "$n" ]] && state="ready"; done
  printf '  %-13s %-36s %s\n' "$n" "${URL[$n]}" "$state"
done
echo
echo "Admin credentials are saved inside WSL at ~/.config/gada/infra-credentials.txt (mode 600)."
echo
echo "Timeline (seconds since the script started):"
printf '  %s\n' "${MARKS[@]}"
[[ "$APPS_OK" == 1 ]] || warn "Some Argo CD applications were not Synced + Healthy in time (see step 5 above)."
echo
echo "Full log: $LOG"
echo "The server is RUNNING and costing money. Use the 'Gada - Destroy' shortcut (gada-destroy.sh) when you are done."
echo
echo "Keep this window open: it keeps the port-forwards alive."
if read -r -p "Press Enter to stop the port-forwards (the server keeps running). " _; then :; else echo "(no interactive terminal)"; fi
stop_forwards
echo "Port-forwards stopped. Run this script again to bring them back."
