#!/usr/bin/env bash
# Exp 7: failure drills. Each: create fault -> detect -> diagnose with basic kubectl.
set -uo pipefail
cd "$(dirname "$0")/../.."
NS=e7
kubectl create ns $NS --dry-run=client -o yaml | kubectl apply -f - >/dev/null
pod() { # name image command [extra json for spec]
cat <<J | kubectl apply -n $NS -f - >/dev/null
{"apiVersion":"v1","kind":"Pod","metadata":{"name":"$1"},
 "spec":{"terminationGracePeriodSeconds":1,"containers":[{"name":"main","image":"$2","command":["sh","-c","$3"],
   "resources":{"requests":{"cpu":"50m","memory":"32Mi"},"limits":{"cpu":"200m","memory":"32Mi"}}}]${4:-}}}
J
}
status() { kubectl get pod $1 -n $NS --no-headers -o custom-columns='POD:.metadata.name,STATUS:.status.containerStatuses[0].state.waiting.reason,TERMINATED:.status.containerStatuses[0].state.terminated.reason,LAST:.status.containerStatuses[0].lastState.terminated.reason,EXIT:.status.containerStatuses[0].lastState.terminated.exitCode,RESTARTS:.status.containerStatuses[0].restartCount'; }

echo "### 1. OOMKilled: limit 32Mi, process fills a 64M buffer"
pod oom busybox:1.36 "echo allocating 64M; dd if=/dev/zero of=/dev/null bs=64M count=1; echo survived"
sleep 15; echo "  kubectl get pod:"; kubectl get pod oom -n $NS --no-headers | sed 's/^/    /'
echo "  diagnose -> status fields:"; status oom | sed 's/^/    /'
echo "  diagnose -> describe (Last State):"; kubectl describe pod oom -n $NS | grep -A4 'Last State' | sed 's/^/    /'

echo; echo "### 2. CrashLoopBackOff: app exits 1 on start"
pod crash busybox:1.36 "echo loading checkpoint /ckpt/step-1000; echo ERROR: checkpoint not found >&2; exit 1"
sleep 40; echo "  kubectl get pod:"; kubectl get pod crash -n $NS --no-headers | sed 's/^/    /'
echo "  diagnose -> logs --previous:"; kubectl logs crash -n $NS --previous 2>&1 | sed 's/^/    /'
echo "  diagnose -> events:"; kubectl get events -n $NS --field-selector involvedObject.name=crash,reason=BackOff -o jsonpath='{.items[-1:].message}{"\n"}' | sed 's/^/    /'

echo; echo "### 3. ImagePullBackOff: image tag does not exist"
pod badimage busybox:no-such-tag-123 "true"
sleep 20; echo "  kubectl get pod:"; kubectl get pod badimage -n $NS --no-headers | sed 's/^/    /'
echo "  diagnose -> events:"; kubectl get events -n $NS --field-selector involvedObject.name=badimage,reason=Failed -o jsonpath='{.items[0].message}{"\n"}' | cut -c1-160 | sed 's/^/    /'

echo; echo "### 4. Node NotReady: stop kubelet on worker3 (containers keep running, heartbeats stop)"
# pod pinned to worker3, tolerating not-ready/unreachable for only 20s (default is 300s) so eviction is visible quickly
pod victim busybox:1.36 "sleep 3600" ',"nodeSelector":{"zone":"c"},"tolerations":[{"key":"node.kubernetes.io/unreachable","operator":"Exists","effect":"NoExecute","tolerationSeconds":20},{"key":"node.kubernetes.io/not-ready","operator":"Exists","effect":"NoExecute","tolerationSeconds":20}]'
kubectl wait --for=condition=Ready pod/victim -n $NS --timeout=60s >/dev/null
echo "  victim on: $(kubectl get pod victim -n $NS -o jsonpath='{.spec.nodeName}')"
docker exec ml-lab-worker3 systemctl stop kubelet; T0=$(date +%s); echo "  kubelet stopped at $(date +%T)"
until kubectl get node ml-lab-worker3 --no-headers | grep -q NotReady; do sleep 2; done
echo "  node NotReady after $(( $(date +%s)-T0 ))s:"; kubectl get node ml-lab-worker3 --no-headers | sed 's/^/    /'
echo "  node condition: $(kubectl get node ml-lab-worker3 -o jsonpath='{range .status.conditions[?(@.type=="Ready")]}{.status} {.reason}: {.message}{end}')"
echo "  taints: $(kubectl get node ml-lab-worker3 -o jsonpath='{range .spec.taints[*]}{.key}:{.effect} {end}')"
until [ -z "$(kubectl get pod victim -n $NS --no-headers 2>/dev/null | grep -v Terminating)" ]; do sleep 2; done
echo "  victim pod evicted after $(( $(date +%s)-T0 ))s (taint-based eviction, tolerationSeconds=20)"
kubectl get events -n $NS --field-selector involvedObject.name=victim -o custom-columns='REASON:.reason,MSG:.message' --no-headers | grep -iE 'taint|evict|delet' | tail -2 | cut -c1-150 | sed 's/^/    /'
echo "  mitigation: restart kubelet"
docker exec ml-lab-worker3 systemctl start kubelet
kubectl wait --for=condition=Ready node/ml-lab-worker3 --timeout=120s >/dev/null && echo "  node Ready again after $(( $(date +%s)-T0 ))s total"
echo "  fake GPU still advertised: $(kubectl get node ml-lab-worker3 -o jsonpath='{.status.allocatable.nvidia\.com/gpu}')"

echo; echo "### cleanup"; kubectl delete ns $NS --wait=false >/dev/null && echo "  namespace e7 deleting"
