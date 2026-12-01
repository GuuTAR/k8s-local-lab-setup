#!/usr/bin/env bash
# Interactive setup for the k8s local lab.
# Phase 1: show info and collect the user's choices.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KIND_CONFIG_TEMPLATE="$SCRIPT_DIR/configuration/kind/kind-config.yaml"
KIND_CONFIG="$SCRIPT_DIR/generated/kind-config.yaml"

print_info() {
  cat <<'EOF'
==============================================
  k8s-local-lab-setup
==============================================
This script sets up a local Kubernetes cluster with kind.

Always installed:
  - kind cluster (1 control plane + 2 workers, see kind-config.yaml)
  - Kubernetes Ingress

Optional components (you will be asked):
  - Kubernetes Dashboard (Headlamp)
  - HashiCorp Vault (Secret Management)
  - Argo CD
  - Prometheus
  - Grafana

Requirements: Linux (Ubuntu), Docker
==============================================

EOF
}

# ask_yes_no "Question" -> echoes "yes" or "no" (default: yes)
ask_yes_no() {
  local answer
  while true; do
    read -r -p "$1 [Y/n]: " answer
    case "${answer,,}" in
      ""|y|yes) echo "yes"; return ;;
      n|no)     echo "no";  return ;;
      *)        echo "Please answer y or n." >&2 ;;
    esac
  done
}

print_info

while true; do
  read -r -p "1. Cluster name [local-lab]: " CLUSTER_NAME
  CLUSTER_NAME="${CLUSTER_NAME:-local-lab}"
  # kind cluster names: lowercase letters, digits, '-' and '.'
  if [[ "$CLUSTER_NAME" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]]; then
    break
  fi
  echo "Invalid name. Use lowercase letters, digits, '-' or '.' (must start and end with a letter or digit)." >&2
done

INSTALL_HEADLAMP=$(ask_yes_no "2. Want to install Kubernetes Dashboard (Headlamp)?")
INSTALL_VAULT=$(ask_yes_no "3. Want to install Vault (Secret Management)?")
INSTALL_ARGOCD=$(ask_yes_no "4. Want to install Argo CD?")
INSTALL_PROMETHEUS=$(ask_yes_no "5. Want to install Prometheus?")
INSTALL_GRAFANA=$(ask_yes_no "6. Want to install Grafana?")

cat <<EOF

==============================================
  Your selections
==============================================
Cluster name                      : $CLUSTER_NAME
Kubernetes Dashboard (Headlamp)   : $INSTALL_HEADLAMP
Vault (Secret Management)         : $INSTALL_VAULT
Argo CD                           : $INSTALL_ARGOCD
Prometheus                        : $INSTALL_PROMETHEUS
Grafana                           : $INSTALL_GRAFANA
==============================================
EOF

# Render kind config from the template with the chosen cluster name.
# The template stays unchanged; the result goes to generated/kind-config.yaml.
mkdir -p "$(dirname "$KIND_CONFIG")"
sed "s/^name:.*/name: ${CLUSTER_NAME}/" "$KIND_CONFIG_TEMPLATE" > "$KIND_CONFIG"
echo
echo "(0/7) kind config written to: $KIND_CONFIG"

# Create the kind cluster from the generated config.
for cmd in docker kind; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "(0/7) Error: '$cmd' is not installed or not in PATH." >&2
    exit 1
  fi
done

if kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
  echo "(1/7) Cluster '$CLUSTER_NAME' already exists, skipping creation."
else
  echo
  echo "(1/7) Creating kind cluster '$CLUSTER_NAME'..."
  kind create cluster --config "$KIND_CONFIG" --wait 5m
fi

kubectl cluster-info --context "kind-$CLUSTER_NAME" 2>/dev/null || true

# Install NGINX Ingress Controller.
KUBE_CONTEXT="kind-$CLUSTER_NAME"
NGINX_INGRESS_VALUES="$SCRIPT_DIR/configuration/helm/nginx-ingress/values.yaml"

for cmd in kubectl helm; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Error: '$cmd' is not installed or not in PATH." >&2
    exit 1
  fi
done

echo
echo "(2/7) Creating namespace 'nginx-ingress'..."
kubectl --context "$KUBE_CONTEXT" create namespace nginx-ingress \
  --dry-run=client -o yaml | kubectl --context "$KUBE_CONTEXT" apply -f -

echo
echo "(2/7) Installing NGINX Ingress Controller..."
helm upgrade --install nginx-ingress \
  oci://ghcr.io/nginx/charts/nginx-ingress \
  --kube-context "$KUBE_CONTEXT" \
  --namespace nginx-ingress \
  --version 2.9.1 \
  --values "$NGINX_INGRESS_VALUES" \
  --wait \
  --timeout 5m

# Install Kubernetes Dashboard (Headlamp) if selected.
HEADLAMP_VALUES="$SCRIPT_DIR/configuration/helm/headlamp/values.yaml"

if [[ "$INSTALL_HEADLAMP" == "yes" ]]; then
  echo
  echo "(3/7) Creating namespace 'headlamp'..."
  kubectl --context "$KUBE_CONTEXT" create namespace headlamp \
    --dry-run=client -o yaml | kubectl --context "$KUBE_CONTEXT" apply -f -

  echo
  echo "(3/7) Installing Headlamp..."
  helm upgrade --install headlamp headlamp \
    --repo https://kubernetes-sigs.github.io/headlamp/ \
    --kube-context "$KUBE_CONTEXT" \
    --namespace headlamp \
    --version 0.46.0 \
    --values "$HEADLAMP_VALUES" \
    --wait \
    --timeout 5m

  echo
  echo "(3/7) Headlamp is available at: http://headlamp.home.arpa:30080"
  echo "      Generate a login token with:"
  echo "      kubectl --context $KUBE_CONTEXT -n headlamp create token headlamp"
else
  echo
  echo "(3/7) Skipping Headlamp."
fi

# Install HashiCorp Vault if selected.
VAULT_VALUES="$SCRIPT_DIR/configuration/helm/vault/values.yaml"
# Unseal key + root token. Keep this file private; output/ is git-ignored.
VAULT_INIT_FILE="$SCRIPT_DIR/output/vault-output.txt"

vault_exec() {
  kubectl --context "$KUBE_CONTEXT" -n vault exec vault-0 -- vault "$@"
}

if [[ "$INSTALL_VAULT" == "yes" ]]; then
  echo
  echo "(4/7) Creating namespace 'vault'..."
  kubectl --context "$KUBE_CONTEXT" create namespace vault \
    --dry-run=client -o yaml | kubectl --context "$KUBE_CONTEXT" apply -f -

  # No --wait: the Vault pod only becomes Ready after it is initialized and
  # unsealed, which happens below.
  # --force-conflicts: the agent injector writes its own caBundle into its
  # webhook config, which conflicts with Helm's server-side apply on upgrade.
  # The injector re-writes the caBundle right after.
  echo
  echo "(4/7) Installing Vault..."
  helm upgrade --install vault vault \
    --repo https://helm.releases.hashicorp.com \
    --kube-context "$KUBE_CONTEXT" \
    --namespace vault \
    --version 0.35.0 \
    --values "$VAULT_VALUES" \
    --force-conflicts

  echo
  echo "(4/7) Waiting for the Vault server to start..."
  for _ in $(seq 1 60); do
    if vault_exec status >/dev/null 2>&1 || [[ $? -eq 2 ]]; then
      break  # exit 0 = unsealed, 2 = sealed; both mean the server answers
    fi
    sleep 5
  done

  # `vault status` exits 2 when sealed, so capture its output instead of piping.
  VAULT_STATUS=$(vault_exec status 2>/dev/null || true)

  if ! grep -Eq '^Initialized +true' <<<"$VAULT_STATUS"; then
    echo "(4/7) Initializing Vault (1 key share, lab setup)..."
    mkdir -p "$(dirname "$VAULT_INIT_FILE")"
    (umask 077; vault_exec operator init -key-shares=1 -key-threshold=1 > "$VAULT_INIT_FILE")
    echo "      Unseal key and root token saved to: $VAULT_INIT_FILE"
    VAULT_STATUS=$(vault_exec status 2>/dev/null || true)
  fi

  if grep -Eq '^Sealed +true' <<<"$VAULT_STATUS"; then
    if [[ ! -f "$VAULT_INIT_FILE" ]]; then
      echo "Error: Vault is sealed and $VAULT_INIT_FILE was not found; unseal it manually." >&2
      exit 1
    fi
    echo "(4/7) Unsealing Vault..."
    UNSEAL_KEY=$(awk '/^Unseal Key 1:/ {print $NF}' "$VAULT_INIT_FILE")
    vault_exec operator unseal "$UNSEAL_KEY" >/dev/null
  fi

  kubectl --context "$KUBE_CONTEXT" -n vault wait --for=condition=Ready pod/vault-0 --timeout=2m

  echo
  echo "(4/7) Vault is available at: http://vault.home.arpa:30080"
  echo "      Root token: see 'Initial Root Token' in $VAULT_INIT_FILE"
else
  echo
  echo "(4/7) Skipping Vault."
fi

# Install Argo CD if selected.
ARGOCD_VALUES="$SCRIPT_DIR/configuration/helm/argocd/values.yaml"

if [[ "$INSTALL_ARGOCD" == "yes" ]]; then
  echo
  echo "(5/7) Creating namespace 'argocd'..."
  kubectl --context "$KUBE_CONTEXT" create namespace argocd \
    --dry-run=client -o yaml | kubectl --context "$KUBE_CONTEXT" apply -f -

  echo
  echo "(5/7) Installing Argo CD..."
  helm upgrade --install argocd argo-cd \
    --repo https://argoproj.github.io/argo-helm \
    --kube-context "$KUBE_CONTEXT" \
    --namespace argocd \
    --version 10.20.2 \
    --values "$ARGOCD_VALUES" \
    --wait \
    --timeout 10m

  echo
  echo "(5/7) Argo CD is available at: http://argocd.home.arpa:30080"
  echo "      Username: admin"
  echo "      Get the initial password with:"
  echo "      kubectl --context $KUBE_CONTEXT -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo"
else
  echo
  echo "(5/7) Skipping Argo CD."
fi

# Install Prometheus if selected.
# Uses the shared 'monitoring' namespace (Grafana goes there too).
PROMETHEUS_VALUES="$SCRIPT_DIR/configuration/helm/prometheus/values.yaml"

if [[ "$INSTALL_PROMETHEUS" == "yes" ]]; then
  echo
  echo "(6/7) Creating namespace 'monitoring'..."
  kubectl --context "$KUBE_CONTEXT" create namespace monitoring \
    --dry-run=client -o yaml | kubectl --context "$KUBE_CONTEXT" apply -f -

  echo
  echo "(6/7) Installing Prometheus..."
  helm upgrade --install prometheus prometheus \
    --repo https://prometheus-community.github.io/helm-charts \
    --kube-context "$KUBE_CONTEXT" \
    --namespace monitoring \
    --version 31.0.0 \
    --values "$PROMETHEUS_VALUES" \
    --wait \
    --timeout 10m

  echo
  echo "(6/7) Prometheus is available at: http://prometheus.home.arpa:30080"
  echo "      In-cluster URL (e.g. for Grafana): http://prometheus-server.monitoring.svc.cluster.local"
else
  echo
  echo "(6/7) Skipping Prometheus."
fi

# Install Grafana if selected.
GRAFANA_VALUES="$SCRIPT_DIR/configuration/helm/grafana/values.yaml"
GRAFANA_PROMETHEUS_VALUES="$SCRIPT_DIR/configuration/helm/grafana/prometheus-datasource.yaml"

if [[ "$INSTALL_GRAFANA" == "yes" ]]; then
  echo
  echo "(7/7) Creating namespace 'monitoring'..."
  kubectl --context "$KUBE_CONTEXT" create namespace monitoring \
    --dry-run=client -o yaml | kubectl --context "$KUBE_CONTEXT" apply -f -

  GRAFANA_VALUES_ARGS=(--values "$GRAFANA_VALUES")
  # Wire up the Prometheus data source and dashboards if Prometheus is in the
  # cluster (installed in this run or an earlier one).
  if kubectl --context "$KUBE_CONTEXT" -n monitoring get service prometheus-server >/dev/null 2>&1; then
    echo "(7/7) Prometheus found: adding data source and dashboards."
    GRAFANA_VALUES_ARGS+=(--values "$GRAFANA_PROMETHEUS_VALUES")
  fi

  echo
  echo "(7/7) Installing Grafana..."
  helm upgrade --install grafana grafana \
    --repo https://grafana-community.github.io/helm-charts \
    --kube-context "$KUBE_CONTEXT" \
    --namespace monitoring \
    --version 14.7.0 \
    "${GRAFANA_VALUES_ARGS[@]}" \
    --wait \
    --timeout 10m

  echo
  echo "(7/7) Grafana is available at: http://grafana.home.arpa:30080"
  echo "      Username: admin"
  echo "      Get the password with:"
  echo "      kubectl --context $KUBE_CONTEXT -n monitoring get secret grafana -o jsonpath='{.data.admin-password}' | base64 -d; echo"
else
  echo
  echo "(7/7) Skipping Grafana."
fi

echo "Kubernetes Cluster setup successfully!"
