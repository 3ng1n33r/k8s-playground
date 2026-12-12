#!/usr/bin/env bash
set -euo pipefail

umask 077

# --------------------------------------------------
# Arguments
# --------------------------------------------------

if [[ "$#" -ne 2 ]]; then
    echo "Usage: $0 <username> <days>"
    echo "Example: KUBE_API_SERVER=https://10.0.0.1:6443 $0 john 30"
    exit 1
fi

USERNAME="$1"
DAYS="$2"

# --------------------------------------------------
# Configuration
# --------------------------------------------------

: "${VAULT_ADDR:=http://127.0.0.1:8200}"
: "${VAULT_TOKEN:?VAULT_TOKEN must be set}"
: "${KUBE_API_SERVER:?KUBE_API_SERVER must be set}"

VAULT_PATH="secret/kubernetes"

CLUSTER_NAME="${CLUSTER_NAME:-kubernetes}"
NAMESPACE="${NAMESPACE:-default}"

export VAULT_ADDR
export VAULT_TOKEN

# --------------------------------------------------
# Files
# --------------------------------------------------

KEY="${USERNAME}.key"
CSR="${USERNAME}.csr"
CRT="${USERNAME}.crt"
KUBECONFIG_FILE="${USERNAME}.kubeconfig"

# --------------------------------------------------
# Validation
# --------------------------------------------------

if ! [[ "$USERNAME" =~ ^[a-zA-Z0-9._@-]+$ ]]; then
    echo "Invalid username: $USERNAME" >&2
    exit 1
fi

if ! [[ "$DAYS" =~ ^[1-9][0-9]*$ ]]; then
    echo "Days must be a positive integer" >&2
    exit 1
fi

for cmd in vault openssl kubectl; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "Required command not found: $cmd" >&2
        exit 2
    fi
done

# --------------------------------------------------
# Temporary directory
# --------------------------------------------------

TMP_DIR="$(mktemp -d)"

CA_CERT="${TMP_DIR}/ca.crt"
CA_KEY="${TMP_DIR}/ca.key"
EXT_FILE="${TMP_DIR}/extensions.cnf"

cleanup() {
    rm -rf "$TMP_DIR"
}

trap cleanup EXIT

# --------------------------------------------------
# Get CA from Vault
# --------------------------------------------------

echo "[1/6] Retrieving CA certificate from Vault..."

vault kv get \
    -field=value \
    "${VAULT_PATH}/ca.crt" > "$CA_CERT"

echo "[2/6] Retrieving CA private key from Vault..."

vault kv get \
    -field=value \
    "${VAULT_PATH}/ca.key" > "$CA_KEY"

# Validate CA files

openssl x509 -in "$CA_CERT" -noout >/dev/null
openssl pkey -in "$CA_KEY" -noout >/dev/null

chmod 600 "$CA_KEY"

# --------------------------------------------------
# Certificate extensions
# --------------------------------------------------

cat > "$EXT_FILE" <<EOF
basicConstraints = CA:FALSE
keyUsage = digitalSignature,keyEncipherment
extendedKeyUsage = clientAuth
EOF

# --------------------------------------------------
# Generate user private key
# --------------------------------------------------

echo "[3/6] Generating user private key..."

openssl genrsa \
    -out "$KEY" \
    2048

# --------------------------------------------------
# Generate CSR
# --------------------------------------------------

echo "Generating CSR..."

openssl req \
    -new \
    -key "$KEY" \
    -subj "/CN=${USERNAME}/O=Kubernetes" \
    -out "$CSR"

# --------------------------------------------------
# Sign user certificate
# --------------------------------------------------

echo "[4/6] Signing user certificate..."

openssl x509 \
    -req \
    -in "$CSR" \
    -CA "$CA_CERT" \
    -CAkey "$CA_KEY" \
    -CAcreateserial \
    -out "$CRT" \
    -days "$DAYS" \
    -extfile "$EXT_FILE"

# --------------------------------------------------
# Create kubeconfig
# --------------------------------------------------

echo "[5/6] Creating kubeconfig..."

# Create clean kubeconfig file
: > "$KUBECONFIG_FILE"

# Cluster configuration
kubectl config set-cluster "$CLUSTER_NAME" \
    --server="$KUBE_API_SERVER" \
    --certificate-authority="$CA_CERT" \
    --embed-certs=true \
    --kubeconfig="$KUBECONFIG_FILE"

# User credentials
kubectl config set-credentials "$USERNAME" \
    --client-certificate="$CRT" \
    --client-key="$KEY" \
    --embed-certs=true \
    --kubeconfig="$KUBECONFIG_FILE"

# Context configuration
CONTEXT="${USERNAME}@${CLUSTER_NAME}"

kubectl config set-context "$CONTEXT" \
    --cluster="$CLUSTER_NAME" \
    --user="$USERNAME" \
    --namespace="$NAMESPACE" \
    --kubeconfig="$KUBECONFIG_FILE"

# Set default context
kubectl config use-context "$CONTEXT" \
    --kubeconfig="$KUBECONFIG_FILE"

chmod 600 "$KUBECONFIG_FILE"

# --------------------------------------------------
# Verify
# --------------------------------------------------

echo "[6/6] Verifying generated files..."

openssl x509 -in "$CRT" -noout -subject -issuer -enddate

kubectl config view \
    --kubeconfig="$KUBECONFIG_FILE" \
    --minify

echo
echo "=========================================="
echo "User certificate successfully generated!"
echo "=========================================="
echo
echo "Username:   $USERNAME"
echo "Validity:   $DAYS days"
echo "API Server: $KUBE_API_SERVER"
echo "Namespace:  $NAMESPACE"
echo
echo "Generated files:"
echo "Private key: $KEY"
echo "CSR:         $CSR"
echo "Certificate: $CRT"
echo "Kubeconfig:  $KUBECONFIG_FILE"
echo
echo "Usage:"
echo "kubectl --kubeconfig=$KUBECONFIG_FILE get pods"
echo
