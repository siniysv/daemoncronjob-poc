#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

KUBECTL_REQUEST_TIMEOUT="${KUBECTL_REQUEST_TIMEOUT:-120s}"

METACONTROLLER_TAG="${METACONTROLLER_TAG:-v4.15.0}"
MC_BASE_URL="https://raw.githubusercontent.com/metacontroller/metacontroller/${METACONTROLLER_TAG}/manifests/production"

CLUSTER_NAME="${CLUSTER_NAME:-kind-daemoncronjob-dev}"
HELM_RELEASE="${HELM_RELEASE:-dco}"
OPERATOR_NS="${OPERATOR_NS:-daemoncronjob-system}"
HELM_UPGRADE_TIMEOUT="${HELM_UPGRADE_TIMEOUT:-600s}"

IMAGE_REPOSITORY="${IMAGE_REPOSITORY:-daemoncronjob/sync-webhook}"
IMAGE_TAG="${IMAGE_TAG:-0.1.0}"
SKIP_IMAGE_BUILD="${SKIP_IMAGE_BUILD:-false}"
SKIP_SAMPLE="${SKIP_SAMPLE:-false}"
KIND_LOAD_METHOD="${KIND_LOAD_METHOD:-auto}"

container_cli() {
  if [[ -n "${CONTAINER_CLI:-}" ]]; then
    echo "${CONTAINER_CLI}"
    return
  fi
  if command -v podman >/dev/null 2>&1; then
    echo podman
    return
  fi
  if command -v docker >/dev/null 2>&1; then
    echo docker
    return
  fi
  echo "" && return 1
}

"${ROOT}/scripts/kind/create-cluster.sh"
"${ROOT}/scripts/kind/label-test-topology.sh"

echo "--- MetaController (${METACONTROLLER_TAG}) manifests (kubectl request timeout=${KUBECTL_REQUEST_TIMEOUT})"
kubectl apply --request-timeout="${KUBECTL_REQUEST_TIMEOUT}" -f "${MC_BASE_URL}/metacontroller-crds-v1.yaml"
kubectl wait --request-timeout="${KUBECTL_REQUEST_TIMEOUT}" --for=condition=Established "crd/compositecontrollers.metacontroller.k8s.io" --timeout=120s
kubectl apply --request-timeout="${KUBECTL_REQUEST_TIMEOUT}" -f "${MC_BASE_URL}/metacontroller-namespace.yaml"
kubectl apply --request-timeout="${KUBECTL_REQUEST_TIMEOUT}" -f "${MC_BASE_URL}/metacontroller-rbac.yaml"
kubectl apply --request-timeout="${KUBECTL_REQUEST_TIMEOUT}" -f "${MC_BASE_URL}/metacontroller.yaml"
kubectl rollout status "statefulset/metacontroller" -n metacontroller --timeout=300s

full_image="${IMAGE_REPOSITORY}:${IMAGE_TAG}"
canon_repository="${IMAGE_REPOSITORY}"
[[ "${canon_repository}" == docker.io/* ]] || canon_repository="docker.io/${canon_repository}"
canonical_full="${canon_repository}:${IMAGE_TAG}"

cli="$(container_cli 2>/dev/null || true)"
[[ "${SKIP_IMAGE_BUILD}" == true ]] || {
  [[ -n "${cli}" ]] || {
    echo "podman/docker required to build webhook image (or set SKIP_IMAGE_BUILD=true)." >&2
    exit 1
  }
}

if [[ "${SKIP_IMAGE_BUILD}" != true ]]; then
  echo "--- Build webhook image (${full_image}) via ${cli} (first builds can take minutes)"
  "${cli}" build -t "${full_image}" "${ROOT}"
fi

resolve_kind_load_method() {
  if [[ "${KIND_LOAD_METHOD}" != auto ]]; then
    echo "${KIND_LOAD_METHOD}"
    return
  fi
  if [[ "${CONTAINER_CLI:-}" == docker ]]; then
    echo docker-image
    return
  fi
  if [[ "${cli}" == podman ]] || [[ "${KIND_EXPERIMENTAL_PROVIDER:-}" == podman ]]; then
    echo archive
    return
  fi
  echo docker-image
}

load_method="$(resolve_kind_load_method)"
echo "--- Load webhook image into KinD (${canonical_full}; method=${load_method})"
[[ -n "${cli}" ]] || {
  echo "podman/docker required to tag/load image into KinD (or install kind's expected CLI)." >&2
  exit 1
}
if [[ "${canonical_full}" != "${full_image}" ]]; then
  echo "--- Tag ${full_image} as ${canonical_full}"
  "${cli}" tag "${full_image}" "${canonical_full}"
fi

KIND_LOAD_TIMEOUT_SEC="${KIND_LOAD_TIMEOUT_SEC:-900}"
run_maybe_timeout() {
  if command -v timeout >/dev/null 2>&1 && [[ -n "${KIND_LOAD_TIMEOUT_SEC:-}" ]]; then
    timeout "${KIND_LOAD_TIMEOUT_SEC}" "$@"
  else
    "$@"
  fi
}

if ! command -v timeout >/dev/null 2>&1; then
  echo "WARN: timeout(1) missing; kind load runs unbounded. Install coreutils-timeout with Podman-backed KinD." >&2
fi

kind_run_load() {
  local rc tmp
  rc=0
  case "${load_method}" in
    archive)
      tmp="$(mktemp /tmp/dcj-sync-webhook-kind-load.XXXXXX.tar)"
      echo "--- Saving ${canonical_full} to ${tmp} (kind load image-archive)"
      if ! "${cli}" save "${canonical_full}" -o "${tmp}"; then
        rm -f "${tmp}"
        echo "ERROR: ${cli} save failed (image ${canonical_full} missing locally?)." >&2
        return 1
      fi
      run_maybe_timeout kind load image-archive "${tmp}" --name "${CLUSTER_NAME}" || rc=$?
      rm -f "${tmp}"
      ;;
    docker-image)
      run_maybe_timeout kind load docker-image "${canonical_full}" --name "${CLUSTER_NAME}" || rc=$?
      ;;
    *)
      echo "Invalid KIND_LOAD_METHOD=${load_method} (use auto, docker-image, or archive)." >&2
      return 2
      ;;
  esac
  return "${rc}"
}

kind_load_wrap() {
  local rc
  if kind_run_load; then return 0; fi
  rc=$?
  if [[ "${rc}" == "124" ]]; then
    echo "ERROR: kind load exceeded ${KIND_LOAD_TIMEOUT_SEC}s. Raise KIND_LOAD_TIMEOUT_SEC or preload the image." >&2
  elif [[ "${load_method}" == docker-image ]] && [[ "${rc}" != "0" ]]; then
    echo "WARN: kind load docker-image failed (rc=${rc}); try KIND_LOAD_METHOD=archive" >&2
  fi
  exit "${rc}"
}
kind_load_wrap

command -v helm >/dev/null 2>&1 || {
  echo "helm required for operator install." >&2
  exit 1
}

echo "--- Helm upgrade operator (${HELM_RELEASE} in ns ${OPERATOR_NS}, helm --wait timeout=${HELM_UPGRADE_TIMEOUT})"
helm upgrade --install "${HELM_RELEASE}" "${ROOT}/charts/daemoncronjob-operator" \
  --namespace "${OPERATOR_NS}" --create-namespace \
  --wait --timeout "${HELM_UPGRADE_TIMEOUT}" \
  --set "image.repository=${IMAGE_REPOSITORY}" \
  --set "image.tag=${IMAGE_TAG}"

kubectl get compositecontroller daemoncronjob || true

if [[ "${SKIP_SAMPLE}" != true ]]; then
  echo "--- Apply sample DaemonCronJob"
  kubectl apply --request-timeout="${KUBECTL_REQUEST_TIMEOUT}" -f "${ROOT}/manifests/samples/daemoncronjob.yaml"
fi

kubectl get --request-timeout="${KUBECTL_REQUEST_TIMEOUT}" daemoncronjobs -n "${OPERATOR_NS}" || true
kubectl get --request-timeout="${KUBECTL_REQUEST_TIMEOUT}" cronjobs -n "${OPERATOR_NS}" -o wide || true
echo "--- Done. Inspect child CronJobs: kubectl get cronjobs -n ${OPERATOR_NS} -o yaml"
