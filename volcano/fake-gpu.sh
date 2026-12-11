#!/usr/bin/env bash
# 通过 patch node.status.capacity，给每个 worker 上报一个伪造的扩展资源 nvidia.com/gpu=4。
# 调度器会把它当作真实的 device plugin GPU 来处理（整数、不可超卖），
# 因此资源争抢实验的结果是确定的，不受 kind 节点共享且超卖的 CPU 影响。
# 背后没有真实硬件：容器只是"占着"这个数量。
set -euo pipefail
GPUS=${GPUS:-4}
for n in $(kubectl get nodes -l pool=train -o jsonpath='{.items[*].metadata.name}'); do
  kubectl patch node "$n" --subresource=status --type=json \
    -p "[{\"op\":\"add\",\"path\":\"/status/capacity/nvidia.com~1gpu\",\"value\":\"$GPUS\"}]" >/dev/null
  echo "$n: nvidia.com/gpu=$GPUS"
done
