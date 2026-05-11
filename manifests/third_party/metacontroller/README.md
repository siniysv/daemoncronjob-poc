# MetaController install (pinned manifests)

Upstream release artefacts only ship `metacontroller.yaml` for the StatefulSet. CRDs plus RBAC live under the Git tag in `manifests/production/`.

E2e script [`scripts/e2e/prepare-env.sh`](../../../scripts/e2e/prepare-env.sh) applies, in order:

1. [`metacontroller-crds-v1.yaml`](https://raw.githubusercontent.com/metacontroller/metacontroller/v4.15.0/manifests/production/metacontroller-crds-v1.yaml)
2. [`metacontroller-namespace.yaml`](https://raw.githubusercontent.com/metacontroller/metacontroller/v4.15.0/manifests/production/metacontroller-namespace.yaml)
3. [`metacontroller-rbac.yaml`](https://raw.githubusercontent.com/metacontroller/metacontroller/v4.15.0/manifests/production/metacontroller-rbac.yaml)
4. [`metacontroller.yaml`](https://raw.githubusercontent.com/metacontroller/metacontroller/v4.15.0/manifests/production/metacontroller.yaml)

Bump the git tag everywhere when moving to another MetaController version.
