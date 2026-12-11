#!/usr/bin/env bash
# 删除 kind 集群：移除它的 4 个 Docker 容器以及集群中的所有数据。
set -euo pipefail
kind delete cluster --name ml-lab
