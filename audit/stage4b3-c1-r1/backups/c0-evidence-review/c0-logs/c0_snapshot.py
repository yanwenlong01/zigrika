import hashlib
import json
import os
import subprocess
import sys
from datetime import datetime

WORK = r"E:/Zigrika-Work/zigrika"
ZIG = r"E:/Zigrika-Work/toolchain/zig-0.16.0/zig.exe"
EXCLUDE_DIRS = {".git", ".zig-cache", "zig-out", "assets"}
P0_FILES = [
    "gamesv/src/network/Message.zig",
    "gamesv/src/network/Connection.zig",
    "gamesv/src/network_reliability_p0_test.zig",
]
KEY_FILES = [
    "build.zig",
    "build.zig.zon",
    "proto/src/aki_generated.zig",
    "gamesv/src/network.zig",
    "gamesv/src/network/SessionSupervisor.zig",
    "gamesv/src/network/State.zig",
    "gamesv/src/network/Message.zig",
    "gamesv/src/network/Connection.zig",
    "gamesv/src/network_reliability_p0_test.zig",
    "gamesv/src/logic/Scene.zig",
    "gamesv/src/main.zig",
    ".gitignore",
]


def run(args, cwd=WORK):
    p = subprocess.run(args, cwd=cwd, capture_output=True)
    return {
        "cmd": args,
        "exit": p.returncode,
        "stdout": p.stdout,
        "stderr": p.stderr,
    }


def sha256_bytes(b):
    return hashlib.sha256(b).hexdigest()


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def manifest(root, exclude_dirs):
    out = {}
    for dirpath, dirnames, filenames in os.walk(root):
        rel_dir = os.path.relpath(dirpath, root).replace("\\", "/")
        if rel_dir == ".":
            rel_dir = ""
        if rel_dir == "":
            dirnames[:] = [d for d in dirnames if d not in exclude_dirs]
        else:
            dirnames[:] = [d for d in dirnames if d not in exclude_dirs]
        for fn in sorted(filenames):
            full = os.path.join(dirpath, fn)
            rel = os.path.relpath(full, root).replace("\\", "/")
            try:
                with open(full, "rb") as f:
                    data = f.read()
                out[rel] = {"bytes": len(data), "sha256": sha256_bytes(data)}
            except OSError as e:
                out[rel] = {"error": str(e)}
    return dict(sorted(out.items()))


def main():
    label = sys.argv[1]
    snap = {
        "label": label,
        "timestamp": datetime.now().astimezone().isoformat(),
        "workcopy": WORK,
        "zig_binary": ZIG,
    }
    zv = run([ZIG, "version"])
    snap["zig_version"] = zv["stdout"].decode(errors="replace").strip()

    head = run(["git", "rev-parse", "HEAD"])
    branch = run(["git", "branch", "--show-current"])
    status = run(["git", "status", "--short"])
    status_full = run(["git", "status", "--porcelain=v1", "-uall"])
    diff = run(["git", "diff", "--no-ext-diff", "--no-color"])
    diff_stat = run(["git", "diff", "--stat", "--no-ext-diff"])
    diff_numstat = run(["git", "diff", "--numstat", "--no-ext-diff"])
    snap["git"] = {
        "head": head["stdout"].decode().strip(),
        "head_exit": head["exit"],
        "branch": branch["stdout"].decode().strip(),
        "status_short": status["stdout"].decode(errors="replace").splitlines(),
        "status_porcelain_untracked_all": status_full["stdout"].decode(errors="replace").splitlines(),
        "diff_sha256": sha256_bytes(diff["stdout"]),
        "diff_bytes": len(diff["stdout"]),
        "diff_stat": diff_stat["stdout"].decode(errors="replace").strip(),
        "diff_numstat": diff_numstat["stdout"].decode(errors="replace").strip(),
    }

    files = {}
    for rel in P0_FILES:
        full = os.path.join(WORK, rel)
        exists = os.path.exists(full)
        entry = {"exists": exists}
        if exists:
            data = open(full, "rb").read()
            entry["bytes"] = len(data)
            entry["sha256"] = sha256_bytes(data)
            st = os.stat(full)
            entry["size_stat"] = st.st_size
        files[rel] = entry
    snap["p0_files"] = files

    keys = {}
    for rel in KEY_FILES:
        full = os.path.join(WORK, rel)
        exists = os.path.exists(full)
        entry = {"exists": exists}
        if exists:
            entry["bytes"] = os.path.getsize(full)
            entry["sha256"] = sha256_file(full)
        keys[rel] = entry
    snap["key_files"] = keys

    snap["source_manifest_excluding_assets_cache_git"] = {
        "file_count": None,
        "files": None,
    }
    src_manifest = manifest(WORK, EXCLUDE_DIRS)
    snap["source_manifest_excluding_assets_cache_git"] = {
        "file_count": len(src_manifest),
        "files": src_manifest,
    }

    state_dir = os.path.join(WORK, "state")
    state_manifest = manifest(state_dir, set()) if os.path.isdir(state_dir) else {}
    snap["state_manifest"] = {
        "file_count": len(state_manifest),
        "total_bytes": sum(v.get("bytes", 0) for v in state_manifest.values()),
        "files": state_manifest,
    }

    assets_dir = os.path.join(WORK, "assets")
    asset_stats = {"exists": os.path.isdir(assets_dir), "file_count": 0, "total_bytes": 0, "max_mtime_ns": 0}
    if os.path.isdir(assets_dir):
        for dirpath, dirnames, filenames in os.walk(assets_dir):
            for fn in filenames:
                full = os.path.join(dirpath, fn)
                try:
                    st = os.stat(full)
                except OSError:
                    continue
                asset_stats["file_count"] += 1
                asset_stats["total_bytes"] += st.st_size
                asset_stats["max_mtime_ns"] = max(asset_stats["max_mtime_ns"], st.st_mtime_ns)
    snap["assets_stats"] = asset_stats

    tl = subprocess.run(
        ["tasklist", "/FO", "CSV", "/NH"], capture_output=True
    )
    pat = ["zigrika", "cfgsv", "loginsv", "gamesv", "helios", "krsdk", "wuthering", "client-win64", "launcher", "qingzhou", "wuwa"]
    procs = []
    text = tl.stdout.decode(errors="replace")
    for line in text.splitlines():
        low = line.lower()
        if any(p in low for p in pat):
            procs.append(line.strip())
    snap["processes"] = {
        "tasklist_exit": tl.returncode,
        "matching_lines": procs,
    }

    out_path = sys.argv[2]
    with open(out_path, "w", encoding="utf-8") as f:
        json.dump(snap, f, ensure_ascii=False, indent=2)
    print(json.dumps({"written": out_path, "timestamp": snap["timestamp"], "head": snap["git"]["head"], "status": snap["git"]["status_short"], "p0": {k: v.get("sha256") for k, v in files.items()}, "source_files": len(src_manifest), "state_files": len(state_manifest), "processes": len(procs)}, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
