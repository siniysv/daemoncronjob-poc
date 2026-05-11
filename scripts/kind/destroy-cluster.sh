#!/usr/bin/env bash
# Tear down the KinD cluster (wrapper around delete-cluster.sh).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec "${SCRIPT_DIR}/delete-cluster.sh"
