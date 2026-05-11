#!/usr/bin/env bash
set -euo pipefail

missing=()

for bin in kubectl kind; do
  if ! command -v "${bin}" >/dev/null 2>&1; then
    missing+=("${bin}")
  fi
done

if ! command -v podman >/dev/null 2>&1 && ! command -v docker >/dev/null 2>&1; then
  missing+=("podman or docker")
fi

helm_ok=1
command -v helm >/dev/null 2>&1 || helm_ok=0

if [[ ${#missing[@]} -gt 0 ]]; then
  echo "Missing required tools:" "${missing[*]}" >&2
  exit 1
fi

if [[ "${helm_ok}" != 1 ]]; then
  echo "Warning: helm not found (needed for charts/e2e)." >&2
fi

exit 0
