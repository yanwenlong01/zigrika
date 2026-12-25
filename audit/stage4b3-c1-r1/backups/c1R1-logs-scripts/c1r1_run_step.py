import json
import os
import subprocess
import sys
from datetime import datetime

LOGDIR = r"E:/Zigrika-Work/reports/c1R1-logs"


def main():
    name = sys.argv[1]
    cwd = sys.argv[2]
    assert sys.argv[3] == "--"
    cmd = sys.argv[4:]
    started = datetime.now().astimezone()
    t0 = started.timestamp()
    try:
        p = subprocess.run(cmd, cwd=cwd, capture_output=True, timeout=900)
        timed_out = False
        rc = p.returncode
        out = p.stdout
        err = p.stderr
    except subprocess.TimeoutExpired as e:
        timed_out = True
        rc = None
        out = e.stdout or b""
        err = (e.stderr or b"") + b"\n[runner] TIMEOUT after 900s\n"
    finished = datetime.now().astimezone()
    duration = finished.timestamp() - t0
    stdout_path = os.path.join(LOGDIR, name + ".stdout.log")
    stderr_path = os.path.join(LOGDIR, name + ".stderr.log")
    with open(stdout_path, "wb") as f:
        f.write(out)
    with open(stderr_path, "wb") as f:
        f.write(err)
    meta = {
        "name": name,
        "command": cmd,
        "cwd": cwd,
        "started_at": started.isoformat(),
        "finished_at": finished.isoformat(),
        "duration_seconds": round(duration, 3),
        "exit_code": rc,
        "timed_out": timed_out,
        "stdout_log": stdout_path,
        "stderr_log": stderr_path,
        "stdout_bytes": len(out),
        "stderr_bytes": len(err),
        "stdout_tail": out.decode(errors="replace")[-3000:],
        "stderr_tail": err.decode(errors="replace")[-3000:],
    }
    with open(os.path.join(LOGDIR, name + ".result.json"), "w", encoding="utf-8") as f:
        json.dump(meta, f, ensure_ascii=False, indent=2)
    with open(os.path.join(LOGDIR, "timeline.jsonl"), "a", encoding="utf-8") as f:
        f.write(json.dumps({k: meta[k] for k in ("name", "started_at", "finished_at", "duration_seconds", "exit_code", "timed_out", "stdout_bytes", "stderr_bytes")}, ensure_ascii=False) + "\n")
    print(json.dumps({k: meta[k] for k in ("name", "started_at", "finished_at", "duration_seconds", "exit_code", "timed_out", "stdout_bytes", "stderr_bytes")}, ensure_ascii=False))
    tail = (out + err).decode(errors="replace").strip()
    print("--- tail ---")
    print(tail[-1500:])


if __name__ == "__main__":
    main()
