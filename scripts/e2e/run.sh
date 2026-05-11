#!/usr/bin/env bash
# End-to-end checks for the sample DaemonCronJob.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

BOOTSTRAP="${E2E_BOOTSTRAP:-${E2E_PREPARE_ENV:-0}}"
DESTRUCTIVE="${E2E_DESTRUCTIVE:-0}"
NOTREADY="${E2E_NOTREADY:-0}"
OPERATOR_NS="${OPERATOR_NS:-daemoncronjob-system}"
DC_DEMO="${E2E_DEMO_NAME:-demo}"
CLUSTER_NAME="${CLUSTER_NAME:-kind-daemoncronjob-dev}"

usage() {
  cat <<'USAGE'
Usage: run.sh [options]

Options:
  --bootstrap        Run scripts/e2e/prepare-env.sh first.
  --destructive      kubectl delete node on the currently pinned us-east worker (needs 2+ us-east workers).
  --with-notready    Stop the container backing the pinned node (Podman/Docker), expect repin, then restart.
  -h, --help         This text.

Environment (optional):
  OPERATOR_NS, DC_DEMO, CLUSTER_NAME, HELM_RELEASE,
  KUBECTL_REQUEST_TIMEOUT (per-request kubectl cap, default 45s),
  E2E_BOOTSTRAP, E2E_PREPARE_ENV, E2E_DESTRUCTIVE, E2E_NOTREADY, E2E_DEBUG.
  With --bootstrap: KIND_LOAD_METHOD, KIND_LOAD_TIMEOUT_SEC, IMAGE_REPOSITORY,
    IMAGE_TAG, KIND_EXPERIMENTAL_PROVIDER.
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bootstrap) BOOTSTRAP=1 ;;
    --destructive) DESTRUCTIVE=1 ;;
    --with-notready) NOTREADY=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown arg: $1" >&2; usage; exit 1 ;;
  esac
  shift
done

if [[ -n "${E2E_DEBUG:-}" ]]; then
  set -x
fi

die() { echo "E2E FAIL: $*" >&2; exit 1; }
log() { echo "E2E: $*"; }

need() { command -v "$1" >/dev/null 2>&1 || die "missing command: $1"; }

need kubectl
need python3

KUBECTL_REQUEST_TIMEOUT="${KUBECTL_REQUEST_TIMEOUT:-45s}"
HELM_RELEASE="${HELM_RELEASE:-dco}"

k() {
  kubectl --request-timeout="${KUBECTL_REQUEST_TIMEOUT}" "$@"
}

e2e_triage() {
  log "--- triage (${OPERATOR_NS} / MetaController)"
  k get daemoncronjobs -n "$OPERATOR_NS" -o wide 2>/dev/null || true
  k get cronjobs -n "$OPERATOR_NS" -l "daemoncronjob.io/name=${DC_DEMO}" -o wide 2>/dev/null || true
  k get deploy,pods -n "$OPERATOR_NS" -o wide 2>/dev/null || true
  k logs -n "$OPERATOR_NS" "deploy/${HELM_RELEASE}-daemoncronjob-operator-webhook" --tail=50 2>/dev/null || log "(webhook deploy logs unavailable)"
  if k get ns metacontroller -o name >/dev/null 2>&1; then
    k get pods -n metacontroller -o wide 2>/dev/null || true
    k logs -n metacontroller statefulset/metacontroller --tail=40 2>/dev/null || true
  fi
  k describe compositecontroller daemoncronjob 2>/dev/null | tail -80 || true
}

py_cron_list() {
  local ns=$1 parent=$2
  k get cronjobs.batch -n "$ns" -o json | python3 -c "
import json, sys
data = json.load(sys.stdin)
out = []
for it in data.get('items', []):
    labels = it.get('metadata', {}).get('labels') or {}
    if labels.get('daemoncronjob.io/name') != sys.argv[1]:
        continue
    ann = it.get('metadata', {}).get('annotations') or {}
    spec = it.get('spec', {}) or {}
    jt = spec.get('jobTemplate', {}) or {}
    pod = (jt.get('spec', {}) or {}).get('template', {}) or {}
    pspec = pod.get('spec', {}) or {}
    out.append({
        'name': it['metadata']['name'],
        'raw': ann.get('daemoncronjob.io/group-value-raw', ''),
        'node': pspec.get('nodeName', ''),
    })
print(json.dumps(out))
" "$parent"
}

demo_nodename() {
  py_cron_list "$OPERATOR_NS" "$DC_DEMO" | python3 -c "
import json, sys
d = json.load(sys.stdin)
if not d:
    sys.exit(1)
node = (d[0].get('node') or '').strip()
if not node:
    sys.exit(1)
print(node)
"
}

demo_nodename_try() { demo_nodename 2>/dev/null || echo ""; }

wait_demo_cron() {
  local i max
  max="${WAIT_DEMO_CRON_ATTEMPTS:-60}"
  log "waiting for CronJob children (DaemonCronJob ${DC_DEMO} in ${OPERATOR_NS}, up to ~$((max * 2))s) ..."
  for i in $(seq 1 "$max"); do
    if py_cron_list "$OPERATOR_NS" "$DC_DEMO" | python3 -c "import json,sys; d=json.load(sys.stdin); sys.exit(0 if d else 1)" 2>/dev/null; then
      log "demo CronJob observed"
      return 0
    fi
    if (( i % 8 == 0 )); then
      log "... still polling (${i}/${max})"
      k get cronjobs.batch -n "$OPERATOR_NS" --ignore-not-found 2>/dev/null | head -5 || true
    fi
    sleep 2
  done
  e2e_triage
  die "timeout waiting for demo CronJob in ns=${OPERATOR_NS}"
}

test_baseline() {
  log "case: baseline (single us-east CronJob for demo; eu-west excluded)"
  local data
  data="$(py_cron_list "$OPERATOR_NS" "$DC_DEMO")"
  echo "$data" | python3 -c "
import json, sys
d = json.load(sys.stdin)
if len(d) != 1:
    sys.exit(f'want 1 demo CronJob got {len(d)}: {d!r}')
if d[0]['raw'] != 'us-east':
    sys.exit(f'want raw=us-east got {d[0]!r}')
if not d[0]['node']:
    sys.exit('empty nodeName')
for row in d:
    if row['raw'] == 'eu-west':
        sys.exit(f'unexpected eu-west child {row!r}')
" || die "baseline demo CronJob expectations"
  log "baseline OK"
}

test_overlap_manifest() {
  log "case: overlap include+exclude exclude wins"
  k apply -f "${ROOT}/manifests/e2e/overlap-include-exclude.yaml"
  local i
  for i in $(seq 1 40); do
    local raw
    raw="$(py_cron_list "$OPERATOR_NS" "overlap-test" | python3 -c "import json,sys; d=json.load(sys.stdin); print(len(d))" 2>/dev/null || echo 0)"
    if [[ "$raw" == "1" ]]; then break; fi
    if (( i % 10 == 0 )); then log "... overlap CronJob wait ${i}/40 (count=${raw})"; fi
    sleep 2
  done
  local data
  data="$(py_cron_list "$OPERATOR_NS" "overlap-test")"
  echo "$data" | python3 -c "
import json, sys
d = json.load(sys.stdin)
if len(d) != 1:
    sys.exit(f'want 1 overlap CronJob got {len(d)}')
if d[0]['raw'] != 'us-east':
    sys.exit(f'want overlap raw=us-east got {d!r}')
" || die "overlap expectations"
  k delete daemoncronjobs.daemoncronjob.io/overlap-test -n "$OPERATOR_NS" --wait=false --ignore-not-found=true || true
  local j
  for j in $(seq 1 30); do
    data="$(py_cron_list "$OPERATOR_NS" "overlap-test")"
    cnt="$(echo "$data" | python3 -c "import json,sys; print(len(json.load(sys.stdin)))")"
    if [[ "$cnt" == "0" ]]; then break; fi
    sleep 2
  done
  data="$(py_cron_list "$OPERATOR_NS" "overlap-test")"
  echo "$data" | python3 -c "
import json, sys
d = json.load(sys.stdin)
if len(d) != 0:
    sys.exit(f'overlap CronJobs remain: {d!r}')
" || die "overlap cleanup"
  log "overlap OK"
}

test_cordon_pin_stable() {
  log "case: cordon only - pinned node unchanged after resync window"
  local pin after
  pin="$(demo_nodename)"
  [[ -n "$pin" ]] || die "empty pin"
  log "cordoning pinned node=${pin}"
  k cordon "$pin"
  log "waiting for resync while node is cordoned"
  sleep 95
  after="$(demo_nodename)"
  k uncordon "$pin"
  [[ "$pin" == "$after" ]] || die "pin changed after cordon (${pin} -> ${after}), expected stable"
  log "cordon OK"
}

us_east_worker_nodes() {
  k get nodes -l region=us-east,role=worker -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'
}

test_kubectl_delete_node_failover() {
  log "case: delete pinned Node object - CronJob repins to another Ready us-east worker"
  mapfile -t east < <(us_east_worker_nodes)
  [[ "${#east[@]}" -ge 2 ]] || {
    log "skip delete-node failover: need >=2 us-east workers, have ${#east[@]}"
    return 0
  }
  local before pin2 i
  before="$(demo_nodename)"
  [[ " ${east[*]} " == *" ${before} "* ]] || die "pinned node ${before} not in us-east worker set (${east[*]})"
  log "kubectl delete node ${before} (failover expectation)"
  k delete node "${before}" --wait=true --timeout=180s || true
  sleep 5
  pin2=""
  for i in $(seq 1 45); do
    pin2="$(demo_nodename_try)"
    if [[ -n "$pin2" && "$pin2" != "$before" ]]; then break; fi
    sleep 3
  done
  pin2="$(demo_nodename)"
  [[ -n "$pin2" ]] || die "no CronJob nodename after delete"
  [[ "$pin2" != "$before" ]] || die "nodename unchanged after deleting ${before}: still ${pin2}"
  log "failover nodename ${before} -> ${pin2} OK"
}

container_for_k8s_node() {
  local pinned=$1 cli
  if command -v podman >/dev/null 2>&1; then
    cli=podman
  elif command -v docker >/dev/null 2>&1; then
    cli=docker
  else
    echo ""
    return 1
  fi
  while read -r cname; do
    [[ "$cname" == *"${CLUSTER_NAME}"*worker* ]] || [[ "$cname" == "${CLUSTER_NAME}-worker"* ]] || continue
    local h
    h="$("$cli" inspect -f '{{.Config.Hostname}}' "$cname" 2>/dev/null || true)"
    if [[ "$h" == "$pinned" ]]; then
      echo "$cname"
      return 0
    fi
  done < <("$cli" ps -a --format '{{.Names}}' | grep "^${CLUSTER_NAME}-" || true)
  echo ""
  return 1
}

test_notready_failover() {
  log "case: container stop -> Node NotReady - expect repin; then restart container"
  local cli
  if command -v podman >/dev/null 2>&1; then cli=podman; elif command -v docker >/dev/null 2>&1; then cli=docker; else
    log "skip not-ready: neither podman nor docker"
    return 0
  fi
  local before pinned cname pin2 i
  before="$(demo_nodename)"
  pinned="$before"
  cname="$(container_for_k8s_node "$pinned" || true)"
  [[ -n "$cname" ]] || die "could not resolve container for node=${pinned} (CLUSTER_NAME=${CLUSTER_NAME})"

  mapfile -t east < <(us_east_worker_nodes)
  [[ "${#east[@]}" -ge 2 ]] || {
    log "skip not-ready failover: need 2+ us-east workers"
    return 0
  }

  log "stopping container ${cname} (${cli}) for node=${pinned}"
  "$cli" stop -t 15 "$cname" || die "failed to stop $cname"
  sleep 10

  pin2=""
  for i in $(seq 1 50); do
    k get node "${pinned}" 2>/dev/null | grep -q NotReady || true
    pin2="$(demo_nodename_try)"
    if [[ -n "$pin2" && "$pin2" != "$before" ]]; then break; fi
    sleep 3
  done
  pin2="$(demo_nodename_try)"
  [[ -n "$pin2" ]] || die "no nodename during not-ready failover"
  [[ "$pin2" != "$before" ]] || die "expected nodename move away from ${before}, still ${pin2}"

  log "restart container ${cname}; node may rejoin Ready"
  "$cli" start "$cname" || die "failed to start $cname"
  k uncordon "${pinned}" 2>/dev/null || true

  sleep 15
  log "not-ready failover OK (${before} -> ${pin2})"
}

case "${BOOTSTRAP}" in 1 | true | yes) BOOTSTRAP=1 ;; esac
case "${DESTRUCTIVE}" in 1 | true | yes) DESTRUCTIVE=1 ;; esac
case "${NOTREADY}" in 1 | true | yes) NOTREADY=1 ;; esac

if [[ "$BOOTSTRAP" == "1" ]]; then
  log "bootstrap: prepare-env.sh"
  need helm
  "$ROOT/scripts/e2e/prepare-env.sh"
fi

wait_demo_cron
test_baseline
test_overlap_manifest
test_cordon_pin_stable

if [[ "$DESTRUCTIVE" == "1" ]] || [[ "$DESTRUCTIVE" == "true" ]]; then
  test_kubectl_delete_node_failover
  log "NOTE: destructive test removed a KinD worker Node; reset with ./scripts/kind/destroy-cluster.sh then ./scripts/kind/create-cluster.sh or ./scripts/e2e/run.sh --bootstrap"
else
  log "destructive failover skipped (pass --destructive or E2E_DESTRUCTIVE=1)"
fi

if [[ "$NOTREADY" == "1" ]] || [[ "$NOTREADY" == "true" ]]; then
  test_notready_failover
else
  log "container not-ready failover skipped (--with-notready or E2E_NOTREADY=1)"
fi

log "all cases passed."
