#!/usr/bin/env python3
"""生成模拟的分布式训练任务，输出 JSON 格式的清单（通过管道交给 `kubectl apply -f -`）。

支持两种后端，便于用*相同*的任务形态对比两个调度器：
  --scheduler default  -> batch/v1 Indexed Job：N 个互相独立的 Pod，没有 gang 语义
  --scheduler volcano  -> batch.volcano.sh Job：N 个 Pod 属于同一个 PodGroup（通过 minAvailable 实现 gang）

每个 worker 通过 sleep --duration 秒来"训练"，期间一直占着它申请的资源，
这正是调度器唯一关心的东西（调度依据的是 requests，而不是实际使用量）。

示例：
  python3 workloads/generator.py --name a1 --team team-a --workers 4 --gpu 1 \
      --scheduler volcano --priority train-low --duration 300 | kubectl apply -f -
"""
import argparse
import sys

import json


def container(a):
    res = {"cpu": a.cpu, "memory": a.mem}
    if a.gpu:
        res["nvidia.com/gpu"] = a.gpu  # 扩展资源：requests 必须等于 limits
    script = (
        'echo "job=$JOB team=$TEAM rank=${RANK:-$VC_TASK_INDEX} node=$NODE start $(date +%T)"; '
        f"sleep {a.duration}; echo done"
    )
    return {
        "name": "train",
        "image": "busybox:1.36",
        "command": ["sh", "-c", script],
        "env": [
            {"name": "JOB", "value": a.name},
            {"name": "TEAM", "value": a.team},
            {"name": "NODE", "valueFrom": {"fieldRef": {"fieldPath": "spec.nodeName"}}},
        ],
        "resources": {"requests": dict(res), "limits": dict(res)},  # Guaranteed QoS 等级
    }


def pod_spec(a, scheduler_name):
    spec = {
        "schedulerName": scheduler_name,
        "restartPolicy": "Never",
        "terminationGracePeriodSeconds": 2,
        "containers": [container(a)],
    }
    if a.priority:
        spec["priorityClassName"] = a.priority
    return spec


def labels(a):
    return {"app": "train", "job": a.name, "team": a.team}


def default_job(a):
    spec = pod_spec(a, "default-scheduler")
    spec["containers"][0]["env"].append(
        {"name": "RANK", "valueFrom": {"fieldRef": {
            "fieldPath": "metadata.annotations['batch.kubernetes.io/job-completion-index']"}}}
    )
    return {
        "apiVersion": "batch/v1",
        "kind": "Job",
        "metadata": {"name": a.name, "labels": labels(a)},
        "spec": {
            "completionMode": "Indexed",
            "completions": a.workers,
            "parallelism": a.workers,
            "backoffLimit": 0,
            "template": {"metadata": {"labels": labels(a)}, "spec": spec},
        },
    }


def volcano_job(a):
    job = {
        "apiVersion": "batch.volcano.sh/v1alpha1",
        "kind": "Job",
        "metadata": {"name": a.name, "labels": labels(a)},
        "spec": {
            "schedulerName": "volcano",
            "queue": a.team,
            "minAvailable": a.min_available or a.workers,
            "tasks": [{
                "name": "worker",
                "replicas": a.workers,
                "template": {"metadata": {"labels": labels(a)}, "spec": pod_spec(a, "volcano")},
            }],
        },
    }
    if a.priority:
        job["spec"]["priorityClassName"] = a.priority  # 任务级优先级，用于抢占和排序
    return job


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--name", required=True)
    p.add_argument("--team", default="team-a", help="团队名，同时也是 Volcano 队列名")
    p.add_argument("--workers", type=int, default=1)
    p.add_argument("--gpu", type=int, default=1, help="每个 worker 申请的伪造 nvidia.com/gpu 数量")
    p.add_argument("--cpu", default="100m")
    p.add_argument("--mem", default="32Mi")
    p.add_argument("--priority", default="", help="PriorityClass 名称，例如 train-low")
    p.add_argument("--duration", type=int, default=600, help="每个 worker 运行的秒数")
    p.add_argument("--scheduler", choices=["default", "volcano"], default="volcano")
    p.add_argument("--min-available", type=int, default=0, help="gang 大小（仅 volcano）；默认等于 workers")
    a = p.parse_args()
    obj = volcano_job(a) if a.scheduler == "volcano" else default_job(a)
    json.dump(obj, sys.stdout, indent=2)


if __name__ == "__main__":
    main()
