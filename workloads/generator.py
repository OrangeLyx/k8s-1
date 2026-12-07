#!/usr/bin/env python3
"""Generate simulated distributed-training jobs as JSON manifests (pipe to `kubectl apply -f -`).

Two backends so experiments can compare schedulers on the *same* workload shape:
  --scheduler default  -> batch/v1 Indexed Job: N independent pods, no gang semantics
  --scheduler volcano  -> batch.volcano.sh Job: N pods in one PodGroup (gang via minAvailable)

Each worker "trains" by sleeping for --duration seconds while holding its requests,
which is all the scheduler cares about (it schedules on requests, not real usage).

Example:
  python3 workloads/generator.py --name a1 --team team-a --workers 4 --gpu 1 \
      --scheduler volcano --priority train-low --duration 300 | kubectl apply -f -
"""
import argparse
import sys

import json


def container(a):
    res = {"cpu": a.cpu, "memory": a.mem}
    if a.gpu:
        res["nvidia.com/gpu"] = a.gpu  # extended resource: requests must equal limits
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
        "resources": {"requests": dict(res), "limits": dict(res)},  # Guaranteed QoS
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
        job["spec"]["priorityClassName"] = a.priority  # job-level priority used by preempt/order
    return job


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--name", required=True)
    p.add_argument("--team", default="team-a", help="also the Volcano queue name")
    p.add_argument("--workers", type=int, default=1)
    p.add_argument("--gpu", type=int, default=1, help="fake nvidia.com/gpu per worker")
    p.add_argument("--cpu", default="100m")
    p.add_argument("--mem", default="32Mi")
    p.add_argument("--priority", default="", help="PriorityClass name, e.g. train-low")
    p.add_argument("--duration", type=int, default=600, help="seconds each worker runs")
    p.add_argument("--scheduler", choices=["default", "volcano"], default="volcano")
    p.add_argument("--min-available", type=int, default=0, help="gang size (volcano); default = workers")
    a = p.parse_args()
    obj = volcano_job(a) if a.scheduler == "volcano" else default_job(a)
    json.dump(obj, sys.stdout, indent=2)


if __name__ == "__main__":
    main()
