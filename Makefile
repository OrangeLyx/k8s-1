.PHONY: setup volcano inspect clean
setup:   ; ./scripts/setup.sh
volcano:
	helm repo add volcano-sh https://volcano-sh.github.io/helm-charts >/dev/null 2>&1 || true
	helm upgrade --install volcano volcano-sh/volcano --version 1.16.1 -n volcano-system --create-namespace --wait
	./volcano/fake-gpu.sh
	kubectl apply -f volcano/priority-classes.yaml -f volcano/queues.yaml -f volcano/scheduler-config.yaml
inspect: ; ./scripts/inspect.sh
clean:   ; ./scripts/cleanup.sh
