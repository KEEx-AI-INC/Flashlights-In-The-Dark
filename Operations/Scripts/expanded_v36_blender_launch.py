#!/usr/bin/env python3
"""Detach the reviewed, checkpointed Apex render without tying it to SSH."""
import argparse
import os
from pathlib import Path
import subprocess
import sys
import time

from expanded_v36_blender_review import BLENDER, SOURCE_BLEND, FINAL_NAME, initialize, load, write_json


def alive(pid):
    try:
        os.kill(int(pid), 0)
        return True
    except ProcessLookupError:
        return False


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--job", required=True)
    parser.add_argument("--states", required=True)
    parser.add_argument("--audio", required=True)
    parser.add_argument("--blend", default=SOURCE_BLEND)
    parser.add_argument("--blender", default=BLENDER)
    parser.add_argument("--workers", type=int, choices=(1, 2), default=2)
    parser.add_argument("--qa-accepted", action="store_true", required=True)
    parser.add_argument("--resume", action="store_true")
    args = parser.parse_args()
    _, job, contract = initialize(args)
    previous = job / "launch.json"
    if previous.exists():
        receipt = load(previous)
        if alive(receipt["supervisorPid"]):
            print({"alreadyRunning": True, "supervisorPid": receipt["supervisorPid"]})
            return
        if not args.resume:
            raise RuntimeError("Previous launch exists; inspect status and use --resume")
    if (job / FINAL_NAME).exists() and (job / "audit/final-validation.json").exists():
        print({"alreadyComplete": True, "final": str(job / FINAL_NAME)})
        return
    (job / "audit").mkdir(exist_ok=True)
    renderer = Path(__file__).resolve().with_name("expanded_v36_blender_review.py")
    command = ["/usr/bin/caffeinate", "-is", sys.executable, str(renderer), "run",
               "--states", args.states, "--audio", args.audio, "--job", str(job),
               "--blend", args.blend, "--blender", args.blender,
               "--workers", str(args.workers), "--qa-accepted"]
    log = job / "production.log"
    with log.open("ab", buffering=0) as output:
        child = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=output,
                                 stderr=subprocess.STDOUT, start_new_session=True)
    receipt = {"supervisorPid": child.pid, "command": command, "job": str(job),
               "contractId": contract["id"], "startedAtUnix": time.time(),
               "workers": args.workers, "productionLog": str(log),
               "renderLock": str(job / "render.lock"), "runtimeEligible": False,
               "completed": False}
    write_json(job / "audit" / f"launch-{child.pid}.json", receipt)
    write_json(previous, receipt)
    print(receipt, flush=True)


if __name__ == "__main__":
    main()
