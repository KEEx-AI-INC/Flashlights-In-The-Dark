#!/usr/bin/env python3
"""Bounded same-quality two-worker comparison against the musical QA strip."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import time

from expanded_v36_blender_review import initialize, load, render_ticks, write_json, SOURCE_BLEND, BLENDER


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--states", required=True)
    parser.add_argument("--audio", required=True)
    parser.add_argument("--job", required=True)
    parser.add_argument("--blend", default=SOURCE_BLEND)
    parser.add_argument("--blender", default=BLENDER)
    parser.add_argument("--start", type=int, required=True)
    parser.add_argument("--count", type=int, default=20)
    args = parser.parse_args()
    # initialize hashes __file__ from the imported renderer, not this helper.
    states, job, signature = initialize(args)
    if args.count < 4 or args.count > 40 or args.start < 0 or args.start + args.count > states["frameCount"]:
        raise ValueError("Use a bounded 4–40-frame comparison inside the reviewed show")
    ticks = list(range(args.start, args.start + args.count))
    root = job / "benchmark-two-worker"
    root.mkdir(exist_ok=False)
    started = time.monotonic()
    groups = [ticks[::2], ticks[1::2]]
    with ThreadPoolExecutor(max_workers=2) as pool:
        tasks = [pool.submit(render_ticks, args, group, root / f"worker-{n}", root / f"worker-{n}.log")
                 for n, group in enumerate(groups)]
        for task in tasks:
            task.result()
    elapsed = time.monotonic() - started
    records = [load(root / f"worker-{n}" / "render-times.json") for n in range(2)]
    serial = [r for r in load(job / "qa" / "exr" / "render-times.json") if r["tick"] in ticks]
    if len(serial) != len(ticks):
        raise ValueError("The corresponding serial QA strip must exist")
    proof = {
        "contractId": signature["id"], "startTick": args.start, "frameCount": args.count,
        "sameQualitySettings": True, "parallelWallSecondsIncludingTwoLoads": elapsed,
        "parallelSecondsPerFrameIncludingLoads": elapsed / args.count,
        "serialWarmSecondsPerFrame": sum(r["renderSeconds"] for r in serial) / args.count,
        "parallelWarmSecondsPerFrame": max(sum(r["renderSeconds"] for r in group[1:]) for group in records) / (args.count - 2),
        "parallelFrames": records, "serialFrames": serial,
    }
    write_json(root / "benchmark.json", proof)
    print(proof, flush=True)


if __name__ == "__main__":
    main()
