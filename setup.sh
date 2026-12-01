#!/usr/bin/env bash
# Interactive setup for the k8s local lab.
# Asks which components to install, creates a kind cluster and installs them.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KIND_CONFIG_TEMPLATE="$SCRIPT_DIR/configuration/kind/kind-config.yaml"
KIND_CONFIG="$SCRIPT_DIR/generated/kind-config.yaml"
OUTPUT_DIR="$SCRIPT_DIR/output"
# Full output of every command (helm, kubectl, kind). output/ is git-ignored.
LOG_FILE="$OUTPUT_DIR/setup.log"
# Unseal key + root token. Keep this file private.
VAULT_INIT_FILE="$OUTPUT_DIR/vault-output.txt"

INGRESS_PORT=30080

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------

# Colours only when writing to a terminal (and NO_COLOR is not set).
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  BOLD=$'\e[1m'; DIM=$'\e[2m'; RED=$'\e[31m'; GREEN=$'\e[32m'
  YELLOW=$'\e[33m'; BLUE=$'\e[34m'; CYAN=$'\e[36m'; RESET=$'\e[0m'
else
  BOLD=""; DIM=""; RED=""; GREEN=""; YELLOW=""; BLUE=""; CYAN=""; RESET=""
fi

if [[ "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" == *UTF-8* || "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" == *utf8* ]]; then
  ICON_OK="✔"; ICON_SKIP="–"; ICON_WARN="!"; ICON_FAIL="✖"; ICON_ARROW="→"
  SPINNER_FRAMES=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)
else
  ICON_OK="OK"; ICON_SKIP="-"; ICON_WARN="!"; ICON_FAIL="X"; ICON_ARROW="->"
  SPINNER_FRAMES=('|' '/' '-' '\')
fi

STEP=0
TOTAL_STEPS=0
START_TIME=$SECONDS

rule()    { printf '%s\n' "${DIM}──────────────────────────────────────────────────────────${RESET}"; }
title()   { echo; rule; printf '  %s\n' "${BOLD}$1${RESET}"; rule; }
step()    { STEP=$((STEP + 1)); echo; printf '%s\n' "${BOLD}${BLUE}[$STEP/$TOTAL_STEPS]${RESET} ${BOLD}$1${RESET}"; }
ok()      { printf '  %s %s\n' "${GREEN}${ICON_OK}${RESET}" "$1"; }
skip()    { printf '  %s %s\n' "${DIM}${ICON_SKIP}" "$1${RESET}"; }
info()    { printf '  %s %s\n' "${CYAN}${ICON_ARROW}${RESET}" "$1"; }
warn()    { printf '  %s %s\n' "${YELLOW}${ICON_WARN}${RESET}" "$1"; }
fail()    { printf '\n  %s %s\n' "${RED}${ICON_FAIL}${RESET}" "${RED}$1${RESET}" >&2; }

fmt_duration() {
  local s=$1
  if (( s >= 60 )); then printf '%dm%02ds' $((s / 60)) $((s % 60)); else printf '%ds' "$s"; fi
}

# run "Description" command [args...]
# Runs the command with its output sent to $LOG_FILE, showing a spinner and
# elapsed time. On failure prints the end of the log and exits.
run() {
  local desc=$1; shift
  local start=$SECONDS status=0

  printf '\n=== %s\n$ %s\n' "$desc" "$*" >>"$LOG_FILE"

  if [[ -t 1 ]]; then
    "$@" >>"$LOG_FILE" 2>&1 &
    local pid=$! i=0
    while kill -0 "$pid" 2>/dev/null; do
      printf '\r  %s %s %s' "${CYAN}${SPINNER_FRAMES[i % ${#SPINNER_FRAMES[@]}]}${RESET}" "$desc" \
        "${DIM}($(fmt_duration $((SECONDS - start))))${RESET}"
      i=$((i + 1))
      sleep 0.1
    done
    wait "$pid" || status=$?
    printf '\r\e[K'
  else
    "$@" >>"$LOG_FILE" 2>&1 || status=$?
  fi

  if (( status == 0 )); then
    printf '  %s %s %s\n' "${GREEN}${ICON_OK}${RESET}" "$desc" "${DIM}($(fmt_duration $((SECONDS - start))))${RESET}"
  else
    fail "$desc failed (exit code $status)"
    echo "    Last lines of $LOG_FILE:" >&2
    tail -n 20 "$LOG_FILE" | sed 's/^/    │ /' >&2
    exit "$status"
  fi
}

# Access details collected during install, printed at the end.
SUMMARY_NAMES=()
SUMMARY_URLS=()
SUMMARY_LOGINS=()
add_summary() { SUMMARY_NAMES+=("$1"); SUMMARY_URLS+=("$2"); SUMMARY_LOGINS+=("$3"); }

# ---------------------------------------------------------------------------
# Prompts
# ---------------------------------------------------------------------------

print_info() {
  title "k8s-local-lab-setup"
  cat <<EOF
  Sets up a local Kubernetes cluster with kind.

  ${BOLD}Always installed${RESET}
    • kind cluster (1 control plane + 2 workers, see kind-config.yaml)
    • NGINX Ingress Controller

  ${BOLD}Optional${RESET} (you will be asked)
    • Kubernetes Dashboard (Headlamp)
    • HashiCorp Vault (Secret Management)
    • Argo CD
    • Prometheus
    • Grafana

  ${BOLD}Requirements${RESET}: Linux (Ubuntu), Docker, kind, kubectl, Helm
EOF
}

# ask_yes_no "Question" -> echoes "yes" or "no" (default: yes)
ask_yes_no() {
  local answer
  while true; do
    read -r -p "  $1 ${DIM}[Y/n]${RESET} " answer
    case "${answer,,}" in
      ""|y|yes) echo "yes"; return ;;
      n|no)     echo "no";  return ;;
      *)        echo "  ${YELLOW}Please answer y or n.${RESET}" >&2 ;;
    esac
  done
}

yes_no_label() {
  if [[ "$1" == "yes" ]]; then printf '%s' "${GREEN}install${RESET}"; else printf '%s' "${DIM}skip${RESET}"; fi
}

print_info

title "Configuration"
while true; do
  read -r -p "  1. Cluster name ${DIM}[local-lab]${RESET} " CLUSTER_NAME
  CLUSTER_NAME="${CLUSTER_NAME:-local-lab}"
  # kind cluster names: lowercase letters, digits, '-' and '.'
  if [[ "$CLUSTER_NAME" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]]; then
    break
  fi
  echo "  ${YELLOW}Invalid name. Use lowercase letters, digits, '-' or '.' (must start and end with a letter or digit).${RESET}" >&2
done

INSTALL_HEADLAMP=$(ask_yes_no "2. Install Kubernetes Dashboard (Headlamp)?")
INSTALL_VAULT=$(ask_yes_no "3. Install Vault (Secret Management)?")
INSTALL_ARGOCD=$(ask_yes_no "4. Install Argo CD?")
INSTALL_PROMETHEUS=$(ask_yes_no "5. Install Prometheus?")
INSTALL_GRAFANA=$(ask_yes_no "6. Install Grafana?")

title "Your selections"
printf '  %-34s %s\n' \
  "Cluster name"                     "${BOLD}$CLUSTER_NAME${RESET}" \
  "NGINX Ingress Controller"         "${GREEN}install${RESET}" \
  "Kubernetes Dashboard (Headlamp)"  "$(yes_no_label "$INSTALL_HEADLAMP")" \
  "Vault (Secret Management)"        "$(yes_no_label "$INSTALL_VAULT")" \
  "Argo CD"                          "$(yes_no_label "$INSTALL_ARGOCD")" \
  "Prometheus"                       "$(yes_no_label "$INSTALL_PROMETHEUS")" \
  "Grafana"                          "$(yes_no_label "$INSTALL_GRAFANA")"

# Base steps: prerequisites, kind config, cluster, ingress. Plus one per selection.
TOTAL_STEPS=4
for choice in "$INSTALL_HEADLAMP" "$INSTALL_VAULT" "$INSTALL_ARGOCD" "$INSTALL_PROMETHEUS" "$INSTALL_GRAFANA"; do
  if [[ "$choice" == "yes" ]]; then TOTAL_STEPS=$((TOTAL_STEPS + 1)); fi
done

mkdir -p "$OUTPUT_DIR"
printf '### setup.sh run started %s (cluster: %s)\n' "$(date '+%F %T')" "$CLUSTER_NAME" >"$LOG_FILE"

title "Installing"
info "Detailed log: ${DIM}$LOG_FILE${RESET}"

KUBE_CONTEXT="kind-$CLUSTER_NAME"

# create_namespace <name>: idempotent namespace creation.
create_namespace() {
  kubectl --context "$KUBE_CONTEXT" create namespace "$1" \
    --dry-run=client -o yaml | kubectl --context "$KUBE_CONTEXT" apply -f -
}

# ---------------------------------------------------------------------------
# Prerequisites
# ---------------------------------------------------------------------------

step "Checking prerequisites"
for cmd in docker kind kubectl helm; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    fail "'$cmd' is not installed or not in PATH."
    exit 1
  fi
  ok "$cmd found"
done

# ---------------------------------------------------------------------------
# kind config
# ---------------------------------------------------------------------------

# Render kind config from the template with the chosen cluster name.
# The template stays unchanged; the result goes to generated/kind-config.yaml.
step "Generating kind config"
mkdir -p "$(dirname "$KIND_CONFIG")"
sed "s/^name:.*/name: ${CLUSTER_NAME}/" "$KIND_CONFIG_TEMPLATE" > "$KIND_CONFIG"
ok "Written to ${DIM}$KIND_CONFIG${RESET}"

# ---------------------------------------------------------------------------
# Cluster
# ---------------------------------------------------------------------------

step "Creating kind cluster '$CLUSTER_NAME'"
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
  skip "Cluster already exists, skipping creation"
else
  run "Creating cluster (this can take a few minutes)" \
    kind create cluster --config "$KIND_CONFIG" --wait 5m
fi
run "Checking cluster API" kubectl cluster-info --context "$KUBE_CONTEXT"

# ---------------------------------------------------------------------------
# NGINX Ingress Controller
# ---------------------------------------------------------------------------

NGINX_INGRESS_VALUES="$SCRIPT_DIR/configuration/helm/nginx-ingress/values.yaml"

step "Installing NGINX Ingress Controller"
run "Creating namespace 'nginx-ingress'" create_namespace nginx-ingress
run "Installing Helm chart nginx-ingress 2.9.1" \
  helm upgrade --install nginx-ingress \
    oci://ghcr.io/nginx/charts/nginx-ingress \
    --kube-context "$KUBE_CONTEXT" \
    --namespace nginx-ingress \
    --version 2.9.1 \
    --values "$NGINX_INGRESS_VALUES" \
    --wait \
    --timeout 5m

# ---------------------------------------------------------------------------
# Kubernetes Dashboard (Headlamp)
# ---------------------------------------------------------------------------

HEADLAMP_VALUES="$SCRIPT_DIR/configuration/helm/headlamp/values.yaml"

if [[ "$INSTALL_HEADLAMP" == "yes" ]]; then
  step "Installing Kubernetes Dashboard (Headlamp)"
  run "Creating namespace 'headlamp'" create_namespace headlamp
  run "Installing Helm chart headlamp 0.46.0" \
    helm upgrade --install headlamp headlamp \
      --repo https://kubernetes-sigs.github.io/headlamp/ \
      --kube-context "$KUBE_CONTEXT" \
      --namespace headlamp \
      --version 0.46.0 \
      --values "$HEADLAMP_VALUES" \
      --wait \
      --timeout 5m
  add_summary "Headlamp" "http://headlamp.home.arpa:$INGRESS_PORT" \
    "token: kubectl --context $KUBE_CONTEXT -n headlamp create token headlamp"
fi

# ---------------------------------------------------------------------------
# HashiCorp Vault
# ---------------------------------------------------------------------------

VAULT_VALUES="$SCRIPT_DIR/configuration/helm/vault/values.yaml"

vault_exec() {
  kubectl --context "$KUBE_CONTEXT" -n vault exec vault-0 -- vault "$@"
}

# Wait until the Vault server answers `vault status`
# (exit 0 = unsealed, 2 = sealed; both mean the server is up).
vault_wait_for_server() {
  local rc
  for _ in $(seq 1 60); do
    rc=0
    vault_exec status >/dev/null 2>&1 || rc=$?
    if (( rc == 0 || rc == 2 )); then return 0; fi
    sleep 5
  done
  echo "Vault server did not respond within 5 minutes" >&2
  return 1
}

vault_init() {
  mkdir -p "$(dirname "$VAULT_INIT_FILE")"
  (umask 077; vault_exec operator init -key-shares=1 -key-threshold=1 > "$VAULT_INIT_FILE")
}

vault_unseal() {
  local key
  key=$(awk '/^Unseal Key 1:/ {print $NF}' "$VAULT_INIT_FILE")
  vault_exec operator unseal "$key" >/dev/null
}

if [[ "$INSTALL_VAULT" == "yes" ]]; then
  step "Installing HashiCorp Vault"
  run "Creating namespace 'vault'" create_namespace vault
  # No --wait: the Vault pod only becomes Ready after it is initialized and
  # unsealed, which happens below.
  # --force-conflicts: the agent injector writes its own caBundle into its
  # webhook config, which conflicts with Helm's server-side apply on upgrade.
  # The injector re-writes the caBundle right after.
  run "Installing Helm chart vault 0.35.0" \
    helm upgrade --install vault vault \
      --repo https://helm.releases.hashicorp.com \
      --kube-context "$KUBE_CONTEXT" \
      --namespace vault \
      --version 0.35.0 \
      --values "$VAULT_VALUES" \
      --force-conflicts
  run "Waiting for the Vault server to start" vault_wait_for_server

  # `vault status` exits 2 when sealed, so capture its output instead of piping.
  VAULT_STATUS=$(vault_exec status 2>/dev/null || true)

  if grep -Eq '^Initialized +true' <<<"$VAULT_STATUS"; then
    skip "Vault already initialized"
  else
    run "Initializing Vault (1 key share, lab setup)" vault_init
    info "Unseal key and root token saved to ${DIM}$VAULT_INIT_FILE${RESET}"
    VAULT_STATUS=$(vault_exec status 2>/dev/null || true)
  fi

  if grep -Eq '^Sealed +true' <<<"$VAULT_STATUS"; then
    if [[ ! -f "$VAULT_INIT_FILE" ]]; then
      fail "Vault is sealed and $VAULT_INIT_FILE was not found; unseal it manually."
      exit 1
    fi
    run "Unsealing Vault" vault_unseal
  else
    skip "Vault already unsealed"
  fi

  run "Waiting for Vault to become Ready" \
    kubectl --context "$KUBE_CONTEXT" -n vault wait --for=condition=Ready pod/vault-0 --timeout=2m
  add_summary "Vault" "http://vault.home.arpa:$INGRESS_PORT" \
    "root token: 'Initial Root Token' in $VAULT_INIT_FILE"
fi

# ---------------------------------------------------------------------------
# Argo CD
# ---------------------------------------------------------------------------

ARGOCD_VALUES="$SCRIPT_DIR/configuration/helm/argocd/values.yaml"

if [[ "$INSTALL_ARGOCD" == "yes" ]]; then
  step "Installing Argo CD"
  run "Creating namespace 'argocd'" create_namespace argocd
  run "Installing Helm chart argo-cd 10.20.2" \
    helm upgrade --install argocd argo-cd \
      --repo https://argoproj.github.io/argo-helm \
      --kube-context "$KUBE_CONTEXT" \
      --namespace argocd \
      --version 10.20.2 \
      --values "$ARGOCD_VALUES" \
      --wait \
      --timeout 10m
  add_summary "Argo CD" "http://argocd.home.arpa:$INGRESS_PORT" \
    "admin / kubectl --context $KUBE_CONTEXT -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo"
fi

# ---------------------------------------------------------------------------
# Prometheus (shared 'monitoring' namespace with Grafana)
# ---------------------------------------------------------------------------

PROMETHEUS_VALUES="$SCRIPT_DIR/configuration/helm/prometheus/values.yaml"

if [[ "$INSTALL_PROMETHEUS" == "yes" ]]; then
  step "Installing Prometheus"
  run "Creating namespace 'monitoring'" create_namespace monitoring
  run "Installing Helm chart prometheus 31.0.0" \
    helm upgrade --install prometheus prometheus \
      --repo https://prometheus-community.github.io/helm-charts \
      --kube-context "$KUBE_CONTEXT" \
      --namespace monitoring \
      --version 31.0.0 \
      --values "$PROMETHEUS_VALUES" \
      --wait \
      --timeout 10m
  info "In-cluster URL: ${DIM}http://prometheus-server.monitoring.svc.cluster.local${RESET}"
  add_summary "Prometheus" "http://prometheus.home.arpa:$INGRESS_PORT" "no login"
fi

# ---------------------------------------------------------------------------
# Grafana
# ---------------------------------------------------------------------------

GRAFANA_VALUES="$SCRIPT_DIR/configuration/helm/grafana/values.yaml"
GRAFANA_PROMETHEUS_VALUES="$SCRIPT_DIR/configuration/helm/grafana/prometheus-datasource.yaml"

if [[ "$INSTALL_GRAFANA" == "yes" ]]; then
  step "Installing Grafana"
  run "Creating namespace 'monitoring'" create_namespace monitoring

  GRAFANA_VALUES_ARGS=(--values "$GRAFANA_VALUES")
  # Wire up the Prometheus data source and dashboards if Prometheus is in the
  # cluster (installed in this run or an earlier one).
  if kubectl --context "$KUBE_CONTEXT" -n monitoring get service prometheus-server >/dev/null 2>&1; then
    info "Prometheus found: adding data source and dashboards"
    GRAFANA_VALUES_ARGS+=(--values "$GRAFANA_PROMETHEUS_VALUES")
  else
    warn "Prometheus not found: installing Grafana without a data source"
  fi

  run "Installing Helm chart grafana 14.7.0" \
    helm upgrade --install grafana grafana \
      --repo https://grafana-community.github.io/helm-charts \
      --kube-context "$KUBE_CONTEXT" \
      --namespace monitoring \
      --version 14.7.0 \
      "${GRAFANA_VALUES_ARGS[@]}" \
      --wait \
      --timeout 10m
  add_summary "Grafana" "http://grafana.home.arpa:$INGRESS_PORT" \
    "admin / kubectl --context $KUBE_CONTEXT -n monitoring get secret grafana -o jsonpath='{.data.admin-password}' | base64 -d; echo"
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

title "${GREEN}${ICON_OK} Kubernetes cluster setup completed${RESET}${BOLD} in $(fmt_duration $((SECONDS - START_TIME)))"
printf '  %-14s %s\n' "Cluster" "$CLUSTER_NAME"
printf '  %-14s %s\n' "kube context" "$KUBE_CONTEXT"
printf '  %-14s %s\n' "Log" "$LOG_FILE"

if (( ${#SUMMARY_NAMES[@]} > 0 )); then
  echo
  echo "  ${BOLD}Services${RESET}"
  for i in "${!SUMMARY_NAMES[@]}"; do
    printf '  %s %-12s %s\n' "${GREEN}${ICON_OK}${RESET}" "${SUMMARY_NAMES[i]}" "${CYAN}${SUMMARY_URLS[i]}${RESET}"
    printf '    %-12s %s\n' "" "${DIM}${SUMMARY_LOGINS[i]}${RESET}"
  done
  echo
  info "*.home.arpa must resolve to this host (DNS record or /etc/hosts entry)."
fi
echo
