#!/usr/bin/env bash
# Deletes the Kind cluster: removes its 4 Docker containers and all state in it.
set -euo pipefail
kind delete cluster --name ml-lab
