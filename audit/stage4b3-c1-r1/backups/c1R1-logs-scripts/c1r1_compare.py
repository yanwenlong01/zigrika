import json
import subprocess
import sys

LOGDIR = r"E:/Zigrika-Work/reports/c1R1-logs"
WORK = r"E:/Zigrika-Work/zigrika"

pre = json.load(open(LOGDIR + "/pre-snapshot.json", encoding="utf-8"))
post = json.load(open(LOGDIR + "/post-snapshot.json", encoding="utf-8"))


def diff_manifest(a, b):
    ak = set(a.keys())
    bk = set(b.keys())
    added = sorted(bk - ak)
    removed = sorted(ak - bk)
    changed = sorted(k for k in (ak & bk) if a[k] != b[k])
    return {"added": added, "removed": removed, "changed": changed}


pre_src = pre["source_manifest_excluding_assets_cache_git"]["files"]
post_src = post["source_manifest_excluding_assets_cache_git"]["files"]
pre_state = pre["state_manifest"]["files"]
post_state = post["state_manifest"]["files"]

out = {
    "git": {
        "pre_head": pre["git"]["head"],
        "post_head": post["git"]["head"],
        "head_unchanged": pre["git"]["head"] == post["git"]["head"],
        "pre_branch": pre["git"]["branch"],
        "post_branch": post["git"]["branch"],
        "pre_status_short": pre["git"]["status_short"],
        "post_status_short": post["git"]["status_short"],
        "pre_diff_sha256": pre["git"]["diff_sha256"],
        "post_diff_sha256": post["git"]["diff_sha256"],
        "diff_sha_changed": pre["git"]["diff_sha256"] != post["git"]["diff_sha256"],
    },
    "p0_files": {
        k: {
            "pre_sha256": pre["p0_files"][k].get("sha256"),
            "post_sha256": post["p0_files"][k].get("sha256"),
            "unchanged": pre["p0_files"][k].get("sha256") == post["p0_files"][k].get("sha256"),
        }
        for k in pre["p0_files"]
    },
    "source_manifest": {
        "pre_count": len(pre_src),
        "post_count": len(post_src),
        **diff_manifest(pre_src, post_src),
    },
    "key_files_changed": sorted(
        k for k in pre["key_files"] if pre["key_files"][k] != post["key_files"].get(k)
    ),
    "state_manifest": {
        "pre_count": len(pre_state),
        "post_count": len(post_state),
        **diff_manifest(pre_state, post_state),
    },
    "assets_stats": {
        "pre": pre["assets_stats"],
        "post": post["assets_stats"],
        "unchanged": pre["assets_stats"] == post["assets_stats"],
    },
    "processes": {
        "pre_count": len(pre["processes"]["matching_lines"]),
        "post_count": len(post["processes"]["matching_lines"]),
        "post_lines": post["processes"]["matching_lines"],
    },
    "zig_version": {"pre": pre["zig_version"], "post": post["zig_version"]},
    "timestamps": {"pre": pre["timestamp"], "post": post["timestamp"]},
}

with open(LOGDIR + "/pre-post-compare.json", "w", encoding="utf-8") as f:
    json.dump(out, f, ensure_ascii=False, indent=2)

status = subprocess.run(["git", "status", "--short"], cwd=WORK, capture_output=True).stdout
status_all = subprocess.run(["git", "status", "--short", "--untracked-files=all"], cwd=WORK, capture_output=True).stdout
diff = subprocess.run(["git", "diff", "--no-ext-diff", "--no-color"], cwd=WORK, capture_output=True).stdout
open(LOGDIR + "/post-git-status.txt", "wb").write(status)
open(LOGDIR + "/post-git-status-all.txt", "wb").write(status_all)
open(LOGDIR + "/post-git-diff.patch", "wb").write(diff)

print(json.dumps(out, ensure_ascii=False, indent=2))
