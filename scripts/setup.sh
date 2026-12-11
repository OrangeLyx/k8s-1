#!/usr/bin/env bash
# 阶段 1：创建 kind 集群（可重复执行）。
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
