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

if ! KIND_BIN="$(find_kind_bin)"; then
  echo "kind executable not found" >&2
  exit 1
fi

"${KIND_BIN}" delete cluster --name "${CLUSTER_NAME}" || true
echo "Deleted cluster '${CLUSTER_NAME}' (if it existed)."
