#!/usr/bin/env bash
set -euo pipefail

kubectl config current-context >/dev/null 2>&1 || {
  echo "kubectl context not configured" >&2
  exit 1
}

declare -a workers
while IFS= read -r node; do
  [[ -n "${node}" ]] || continue
  workers+=("${node}")
done < <(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | grep -v -- '-control-plane$' || true)

if [[ ${#workers[@]} -eq 0 ]]; then
  echo "No non-control-plane nodes found." >&2
  exit 1
fi

for i in "${!workers[@]}"; do
  n="${workers[$i]}"
  kubectl label node "${n}" role=worker --overwrite
  # Two-node layout: stay in same region. With three+, put the third worker in eu-west so excludeValues demos work.
  if [[ "${#workers[@]}" -ge 3 && "${i}" -eq 2 ]]; then
    kubectl label node "${n}" region=eu-west --overwrite
  else
    kubectl label node "${n}" region=us-east --overwrite
  fi
  echo "labeled ${n}: role=worker region=$(kubectl get node "${n}" -o jsonpath='{.metadata.labels.region}')"
done

kubectl get nodes -L region,role
