#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${ENV_FILE:-${SCRIPT_DIR}/.env.kind}"

if [[ -f "${ENV_FILE}" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "${ENV_FILE}"
  set +a
fi

CLUSTER_NAME="${CLUSTER_NAME:-kind-daemoncronjob-dev}"
export KIND_NODE_IMAGE="${KIND_NODE_IMAGE:-kindest/node:v1.34.0}"

find_kind_bin() {
  if command -v kind >/dev/null 2>&1; then
    command -v kind
    return
  fi
  if [[ -x "${HOME}/.local/bin/kind" ]]; then
    echo "${HOME}/.local/bin/kind"
    return
  fi
  return 1
}

"${SCRIPT_DIR}/check-prereqs.sh"

if ! KIND_BIN="$(find_kind_bin)"; then
  echo "kind executable not found" >&2
  exit 1
fi

clusters_out="$("${KIND_BIN}" get clusters)"
if printf '%s\n' "${clusters_out}" | grep -qxF "${CLUSTER_NAME}"; then
  echo "Cluster '${CLUSTER_NAME}' already exists."
  kubectl config use-context "kind-${CLUSTER_NAME}" >/dev/null || true
  kubectl get nodes -o wide
  exit 0
fi

tmp_cfg="$(mktemp)"
cleanup() { rm -f "${tmp_cfg}"; }
trap cleanup EXIT

sed "s|kindest/node:v1.34.0|${KIND_NODE_IMAGE}|g" "${SCRIPT_DIR}/kind-config.yaml" > "${tmp_cfg}"

echo "Creating KinD cluster '${CLUSTER_NAME}' (${KIND_NODE_IMAGE}) ... (typically 2–10+ minutes pulling node image)"
if [[ -n "${KIND_EXPERIMENTAL_PROVIDER:-}" ]]; then
  export KIND_EXPERIMENTAL_PROVIDER
fi

"${KIND_BIN}" create cluster --name "${CLUSTER_NAME}" --config "${tmp_cfg}" --wait 300s

kubectl config use-context "kind-${CLUSTER_NAME}" >/dev/null
kubectl get nodes -o wide
