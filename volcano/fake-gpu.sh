#!/usr/bin/env bash
# Advertise a fake extended resource nvidia.com/gpu=4 on every worker by patching node.status.capacity.
# The scheduler treats it exactly like a real device-plugin GPU (integer, non-overcommittable),
# so contention experiments are deterministic instead of depending on Kind's shared, overcommitted CPU.
# Nothing actually backs it: containers just "hold" the count.
set -euo pipefail
GPUS=${GPUS:-4}
for n in $(kubectl get nodes -l pool=train -o jsonpath='{.items[*].metadata.name}'); do
  kubectl patch node "$n" --subresource=status --type=json \
    -p "[{\"op\":\"add\",\"path\":\"/status/capacity/nvidia.com~1gpu\",\"value\":\"$GPUS\"}]" >/dev/null
  echo "$n: nvidia.com/gpu=$GPUS"
done
