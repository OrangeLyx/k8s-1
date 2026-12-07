#!/usr/bin/env python3
"""Print per-queue GPU request/deserved/allocated/share from Volcano scheduler metrics (read on stdin).

Usage:
  kubectl get --raw /api/v1/namespaces/volcano-system/services/volcano-scheduler-service:8080/proxy/metrics \
    | python3 scripts/queue_stats.py
"""
import collections
import re
import sys

RES = re.compile(r'volcano_queue_(allocated|deserved|request)_scalar_resources\{queue_name="([^"]+)",resource="nvidia.com/gpu"\} (\S+)')
SHARE = re.compile(r'volcano_queue_share\{queue_name="([^"]+)"\} (\S+)')

stats = collections.defaultdict(dict)
for line in sys.stdin:
    if m := RES.match(line):
        stats[m.group(2)][m.group(1)] = float(m.group(3))
    elif m := SHARE.match(line):
        stats[m.group(1)]["share"] = float(m.group(2))

for q in sorted(stats):
    if q in ("root",):
        continue
    v = stats[q]
    print(f"  {q:8s} gpu request={v.get('request', 0):g} deserved={v.get('deserved', 0):g} "
          f"allocated={v.get('allocated', 0):g} share={v.get('share', 0):.2f}")
