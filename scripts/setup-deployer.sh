#!/usr/bin/env bash
# Apply bootstrap.yaml on the node (ssh + sudo, so no admin creds stored locally)
# and write a deploy-only kubeconfig context. Safe to re-run.
#
# Usage: scripts/setup-deployer.sh [--rotate]   (--rotate: revoke and reissue the token)
# Env: SSH_HOST (k3s), SSH_OPTS, KUBE_API_SERVER (node InternalIP:6443),
#      KUBE_CONTEXT (k3s-home), NAMESPACE (website)
set -euo pipefail

SSH_HOST=${SSH_HOST:-k3s}
SSH_OPTS=${SSH_OPTS:-}
KUBE_CONTEXT=${KUBE_CONTEXT:-k3s-home}
NAMESPACE=${NAMESPACE:-website}
SA=deployer
SECRET=deployer-token
MANIFEST="$(cd "$(dirname "$0")/.." && pwd)/bootstrap.yaml"

ROTATE=0
case "${1:-}" in
  --rotate) ROTATE=1 ;;
  "") ;;
  *) echo "usage: $0 [--rotate]" >&2; exit 2 ;;
esac

# ssh joins args into one remote shell string, so escape each
# shellcheck disable=SC2086  # SSH_OPTS is intentionally word-split
remote_kubectl() { ssh -o BatchMode=yes $SSH_OPTS "$SSH_HOST" "sudo -n k3s kubectl $(printf '%q ' "$@")"; }

command -v kubectl >/dev/null || { echo "kubectl not found locally" >&2; exit 1; }
command -v envsubst >/dev/null || { echo "envsubst not found (apt install gettext-base)" >&2; exit 1; }
[ -f "$MANIFEST" ] || { echo "missing $MANIFEST" >&2; exit 1; }
# RFC 1123 label; also stops YAML injection via envsubst
[[ "$NAMESPACE" =~ ^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$ ]] \
  || { echo "invalid NAMESPACE: '$NAMESPACE'" >&2; exit 2; }
export NAMESPACE

# shellcheck disable=SC2016  # the single quotes are deliberate
RENDERED=$(envsubst '${NAMESPACE}' < "$MANIFEST")
if grep -q '\${' <<<"$RENDERED"; then
  echo "unrendered placeholder left in $MANIFEST" >&2; exit 1
fi

if [ "$ROTATE" = 1 ]; then
  # The token is derived from the SA uid, so only a new SA gives a new token
  echo "==> Revoking current token (recreating ServiceAccount)"
  remote_kubectl delete secret "$SECRET" -n "$NAMESPACE" --ignore-not-found --wait
  remote_kubectl delete serviceaccount "$SA" -n "$NAMESPACE" --ignore-not-found --wait
fi

echo "==> Applying $(basename "$MANIFEST") for namespace $NAMESPACE (namespace + deployer RBAC)"
remote_kubectl apply -f - <<<"$RENDERED"

echo "==> Waiting for token"
TOKEN=""
for _ in $(seq 1 20); do
  TOKEN=$(remote_kubectl get secret "$SECRET" -n "$NAMESPACE" -o 'jsonpath={.data.token}' | base64 -d)
  [ -n "$TOKEN" ] && break
  sleep 1
done
[ -n "$TOKEN" ] || { echo "token was not populated" >&2; exit 1; }

if [ -z "${KUBE_API_SERVER:-}" ]; then
  NODE_IP=$(remote_kubectl get nodes -o 'jsonpath={.items[0].status.addresses[?(@.type=="InternalIP")].address}')
  NODE_IP=${NODE_IP%% *}  # dual-stack: keep IPv4
  KUBE_API_SERVER="https://${NODE_IP}:6443"
  echo "    KUBE_API_SERVER not set; using node InternalIP ($KUBE_API_SERVER)"
fi

echo "==> Writing kubeconfig context $KUBE_CONTEXT"
umask 077
CA_FILE=$(mktemp)
trap 'rm -f "$CA_FILE"' EXIT
remote_kubectl get secret "$SECRET" -n "$NAMESPACE" -o 'jsonpath={.data.ca\.crt}' | base64 -d > "$CA_FILE"

kubectl config set-cluster "$KUBE_CONTEXT" --server="$KUBE_API_SERVER" \
  --certificate-authority="$CA_FILE" --embed-certs=true >/dev/null
kubectl config set-credentials "$KUBE_CONTEXT-$SA" --token="$TOKEN" >/dev/null
kubectl config set-context "$KUBE_CONTEXT" --cluster="$KUBE_CONTEXT" \
  --user="$KUBE_CONTEXT-$SA" --namespace="$NAMESPACE" >/dev/null
unset TOKEN
chmod 600 "${KUBECONFIG:-$HOME/.kube/config}" 2>/dev/null || true

echo "==> Verifying"
kubectl --context "$KUBE_CONTEXT" auth can-i patch deployments -n "$NAMESPACE" >/dev/null \
  || { echo "deployer cannot patch deployments in $NAMESPACE" >&2; exit 1; }
if kubectl --context "$KUBE_CONTEXT" auth can-i list pods -n kube-system >/dev/null 2>&1; then
  echo "deployer can reach kube-system: RBAC is too broad" >&2; exit 1
fi
echo "OK: context '$KUBE_CONTEXT' -> $KUBE_API_SERVER (namespace $NAMESPACE)"
