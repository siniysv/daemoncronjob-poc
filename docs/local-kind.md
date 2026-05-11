# Local KinD Notes

The local e2e flow builds the webhook image on the host and loads it into the
KinD node runtime before Helm installs the chart.

This extra step matters because Kubernetes pulls images from the container
runtime inside each KinD node. A host image named
`daemoncronjob/sync-webhook:0.1.0` is not visible there until it is loaded.

With Podman-backed KinD, loading a short image name can still fail because
Kubernetes resolves it as `docker.io/daemoncronjob/sync-webhook:0.1.0`.
`scripts/e2e/prepare-env.sh` keeps the local workaround:

```bash
podman tag daemoncronjob/sync-webhook:0.1.0 docker.io/daemoncronjob/sync-webhook:0.1.0
podman save docker.io/daemoncronjob/sync-webhook:0.1.0 -o /tmp/sync-webhook.tar
kind load image-archive /tmp/sync-webhook.tar --name kind-daemoncronjob-dev
```

The script defaults to `kind load image-archive` for Podman and
`kind load docker-image` for Docker. Override with:

```bash
KIND_LOAD_METHOD=archive ./scripts/e2e/prepare-env.sh
KIND_LOAD_METHOD=docker-image ./scripts/e2e/prepare-env.sh
```

If the webhook Pod reports `ImagePullBackOff`, check that the image exists in
the KinD node runtime and that Helm installed the same repository and tag:

```bash
kubectl get pod -n daemoncronjob-system -o wide
docker exec kind-daemoncronjob-dev-worker crictl images | grep sync-webhook
```
