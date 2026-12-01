#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# seal-secrets.sh - turn plaintext credentials into SealedSecrets.
#
# Usage:  scripts/seal-secrets.sh <local|gke>
#
# Plaintext is read from the environment (or prompted for, silently) and piped
# straight into `kubeseal`; it is never written to disk. Only the encrypted
# output lands in gitops/secrets/<env>/, which is safe to commit.
#
#   ELASTIC_PASSWORD         Elasticsearch `elastic` user password   (required)
#   GRAFANA_ADMIN_PASSWORD   Grafana admin password                  (required)
#   KIBANA_ENCRYPTION_KEY    >=32 chars; generated if unset - NOTE: sealing a
#                            new key rotates it, so persist it if you care
#   GEMINI_API_KEY           LLM key for the triage agent (optional: if unset,
#                            the triage-llm-credentials secret is skipped)
#   ELASTIC_USERNAME         default: elastic
#   GRAFANA_ADMIN_USER       default: admin
#
# Optional controller settings:
#   SEALED_SECRETS_NS        default: kube-system
#   SEALED_SECRETS_NAME      default: sealed-secrets-controller (upstream controller.yaml)
#   SEALED_SECRETS_CERT      path to a PEM cert (offline sealing, no cluster)
#   KUBECONFIG / KUBE_CONTEXT as usual for kubectl
#
# Requires: kubeseal, and kubectl (for `create secret --dry-run`).
# Sealed with the default `strict` scope: each file only decrypts as the exact
# name + namespace below.
# ---------------------------------------------------------------------------
set -euo pipefail

ENV_NAME="${1:-}"
case "$ENV_NAME" in local|gke) ;; *) echo "usage: $0 <local|gke>" >&2; exit 2 ;; esac

for bin in kubectl kubeseal; do
  command -v "$bin" >/dev/null || { echo "error: $bin not found in PATH" >&2; exit 1; }
done

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${REPO_ROOT}/gitops/secrets/${ENV_NAME}"
CTRL_NS="${SEALED_SECRETS_NS:-kube-system}"
CTRL_NAME="${SEALED_SECRETS_NAME:-sealed-secrets-controller}"
mkdir -p "$OUT_DIR"

need() { # VAR - prompt silently if not exported
  local var="$1"
  if [[ -z "${!var:-}" ]]; then
    [[ -t 0 ]] || { echo "error: $var is not set" >&2; exit 1; }
    read -r -s -p "$var: " "$var"; echo
    export "${var?}"
  fi
}
need ELASTIC_PASSWORD
need GRAFANA_ADMIN_PASSWORD
KIBANA_ENCRYPTION_KEY="${KIBANA_ENCRYPTION_KEY:-$(openssl rand -hex 32)}"
ELASTIC_USERNAME="${ELASTIC_USERNAME:-elastic}"
GRAFANA_ADMIN_USER="${GRAFANA_ADMIN_USER:-admin}"

KUBESEAL_ARGS=(--format yaml)
if [[ -n "${SEALED_SECRETS_CERT:-}" ]]; then
  KUBESEAL_ARGS+=(--cert "$SEALED_SECRETS_CERT")
else
  KUBESEAL_ARGS+=(--controller-namespace "$CTRL_NS" --controller-name "$CTRL_NAME")
fi

seal() { # <name> <namespace> key=value...
  local name="$1" ns="$2"; shift 2
  local args=() kv
  for kv in "$@"; do args+=("--from-literal=${kv}"); done
  kubectl create secret generic "$name" --namespace "$ns" "${args[@]}" \
      --dry-run=client -o yaml \
    | kubeseal "${KUBESEAL_ARGS[@]}" > "${OUT_DIR}/${name}.yaml"
  echo "sealed ${ns}/${name} -> gitops/secrets/${ENV_NAME}/${name}.yaml"
}

seal elasticsearch-master-credentials logging \
  "username=${ELASTIC_USERNAME}" "password=${ELASTIC_PASSWORD}" "elastic=${ELASTIC_PASSWORD}"
seal kibana-credentials logging \
  "username=${ELASTIC_USERNAME}" "password=${ELASTIC_PASSWORD}" "encryptionkey=${KIBANA_ENCRYPTION_KEY}"
seal logstash-es-credentials logging \
  "username=${ELASTIC_USERNAME}" "password=${ELASTIC_PASSWORD}"
seal grafana-admin-credentials monitoring \
  "admin-user=${GRAFANA_ADMIN_USER}" "admin-password=${GRAFANA_ADMIN_PASSWORD}"
seal grafana-es-credentials monitoring \
  "password=${ELASTIC_PASSWORD}"

# Layer E (triage namespace): ES basic-auth for elasticsearch-mcp + LLM key.
seal triage-es-credentials triage \
  "username=${ELASTIC_USERNAME}" "password=${ELASTIC_PASSWORD}"
if [[ -n "${GEMINI_API_KEY:-}" ]]; then
  seal triage-llm-credentials triage "api_key=${GEMINI_API_KEY}"
else
  echo "skipped triage-llm-credentials (GEMINI_API_KEY not set)"
fi

echo "Done. Review and commit gitops/secrets/${ENV_NAME}/ (encrypted only)."
