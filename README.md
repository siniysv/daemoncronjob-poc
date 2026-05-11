# DaemonCronJob operator

`DaemonCronJob` is a small Metacontroller-based operator for running one
scheduled workload per node-label group.

The custom resource embeds a normal `batch/v1` CronJob spec under
`spec.cronJob`. The webhook reads Nodes, groups them by
`spec.targetNodes.groupByLabel`, and creates one child CronJob for each group.
Each child CronJob is pinned to one Ready node in that group with
`spec.jobTemplate.spec.template.spec.nodeName`.

This is useful when a regular CronJob plus `topologySpreadConstraints` is close
but not exact enough: topology spread can distribute Pods that already exist,
but it does not create one scheduled workload per current node group.

## Layout

- `cmd/sync-webhook/` - Metacontroller sync webhook.
- `charts/daemoncronjob-operator/` - Helm chart, CRD, RBAC, webhook Deployment,
  and `CompositeController`.
- `manifests/samples/` - Example `DaemonCronJob`.
- `scripts/e2e/` - Local KinD bootstrap and e2e checks.
- `scripts/kind/` - KinD cluster helpers.

## Install

Install [Metacontroller](https://metacontroller.github.io/metacontroller/guide/install.html)
first. This chart does not bundle it.

Build and push the webhook image, then install the chart:

```bash
helm upgrade --install dco charts/daemoncronjob-operator \
  --namespace daemoncronjob-system --create-namespace \
  --wait \
  --set image.repository=my.registry.example/daemoncronjob/sync-webhook \
  --set image.tag=0.1.0
```

Create a `DaemonCronJob`:

```yaml
apiVersion: daemoncronjob.io/v1alpha1
kind: DaemonCronJob
metadata:
  name: demo
spec:
  cronJob:
    schedule: "*/5 * * * *"
    jobTemplate:
      spec:
        template:
          spec:
            restartPolicy: OnFailure
            containers:
              - name: scan
                image: busybox:1.36
                command: ["sh", "-c", "date; hostname"]
  targetNodes:
    groupByLabel: eks.amazonaws.com/nodegroup
```

The webhook only needs `nodes` `get/list/watch`. Metacontroller owns applying
the child CronJobs.

## Local Demo

The local scripts create a KinD cluster, install Metacontroller, build the
webhook image, load it into KinD, install the chart, and apply the sample:

```bash
export KIND_EXPERIMENTAL_PROVIDER=podman
./scripts/e2e/prepare-env.sh
```

Run the e2e checks:

```bash
make e2e-local
```

Or bootstrap and test in one step:

```bash
make e2e
```

The local setup keeps a small Podman/KinD image-loading workaround because
kubelets inside KinD do not see images from the host image store. See
[`docs/local-kind.md`](docs/local-kind.md).

## Verify

```bash
kubectl get daemoncronjobs -A
kubectl get cronjobs -n daemoncronjob-system \
  -l daemoncronjob.io/name=demo \
  -o 'custom-columns=NAME:.metadata.name,GROUP:.metadata.annotations.daemoncronjob\.io\/group-value-raw,NODE:.metadata.labels.daemoncronjob\.io\/node,LAST:.status.lastScheduleTime'
```

## Notes

- A cordoned but Ready node keeps its existing pin.
- A deleted or NotReady pinned node causes the child CronJob to move to another
  Ready node in the same group.
- Network policies, mTLS, and production hardening are out of scope for this
  demo.
