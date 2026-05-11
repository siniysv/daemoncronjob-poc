IMAGE ?= daemoncronjob/sync-webhook:0.1.0
CHART ?= charts/daemoncronjob-operator

.PHONY: docker-build helm-template helm-lint helm-chart-test lint e2e e2e-local e2e-full
docker-build:
	docker build -t $(IMAGE) .

helm-template:
	helm template daemoncronjob-test $(CHART) --namespace daemoncronjob-system

helm-lint:
	helm lint $(CHART)

helm-chart-test: helm-lint
	helm template daemoncronjob-test $(CHART) --namespace daemoncronjob-system >/dev/null
	helm template daemoncronjob-test $(CHART) --namespace daemoncronjob-system -f $(CHART)/ci/ci-default.yaml >/dev/null

lint:
	test -f go.sum && podman run --rm -v "$$(pwd)":/w:rw,Z -w /w golang:1.22-alpine sh -c 'go vet ./... && go build ./...'

e2e:
	chmod +x scripts/kind/*.sh scripts/e2e/*.sh
	E2E_BOOTSTRAP=1 ./scripts/e2e/run.sh

e2e-local:
	chmod +x scripts/e2e/run.sh
	./scripts/e2e/run.sh

e2e-full:
	chmod +x scripts/kind/*.sh scripts/e2e/*.sh
	E2E_BOOTSTRAP=1 E2E_DESTRUCTIVE=1 E2E_NOTREADY=1 ./scripts/e2e/run.sh
