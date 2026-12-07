#!/usr/bin/env bash
# Phase 1: create the Kind cluster (idempotent).
set -euo pipefail
cd "$(dirname "$0")/.."
docker info >/dev/null 2>&1 || { echo "Docker is not running (open -a Docker)"; exit 1; }
if kind get clusters | grep -qx ml-lab; then
  echo "cluster ml-lab already exists"
else
  kind create cluster --config cluster/kind-config.yaml
fi
kubectl wait --for=condition=Ready nodes --all --timeout=180s
kubectl get nodes -L pool,zone
