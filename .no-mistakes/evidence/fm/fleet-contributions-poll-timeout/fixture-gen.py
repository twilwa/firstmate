import json, os, sys
home = sys.argv[1]
n_tasks = int(sys.argv[2]); n_final = int(sys.argv[3]); n_open = int(sys.argv[4])
extras = sys.argv[5] if len(sys.argv) > 5 else ""
HEAD = "a"*40
NOW = "2026-09-16T08:00:00Z"
for d in ("data", "state", "config", "projects", "fakebin", "forge", "root/bin", "wt"):
    os.makedirs(os.path.join(home, d), exist_ok=True)
backlog = ["# Backlog", "", "## Queued"]
def rec(url, state, kind="pr", checked=NOW, error=None, retired=None, nreviews=3):
    obs = {"head": HEAD, "state": state, "draft": False, "mergeable": "mergeable",
           "review_decision": "APPROVED", "can_merge": False,
           "checks": [{"name": f"lane-{k}", "id": k, "status": "completed", "conclusion": "success", "started_at": NOW} for k in range(6)],
           "reviews": [{"id": 100+k, "state": "APPROVED", "submitted_at": NOW, "commit_id": HEAD, "user": {"login": f"rev{k}"}} for k in range(nreviews)],
           "events": [], "ready": False}
    r = {"url": url, "kind": kind, "checked_at": checked, "error": error, "pending": [],
         "seen": [f"comment:{k}" for k in range(8)], "verdict": None, "observation": obs}
    if retired: r["retired"] = retired
    return r
def write(task, records):
    os.makedirs(os.path.join(home, "data", task), exist_ok=True)
    with open(os.path.join(home, "data", task, "contributions.json"), "w") as f:
        json.dump({"schema": "fm-contributions.v1", "task": task, "records": records}, f)
        f.write("\n")
num = 2000
# open tasks: one open record each, backlog-linked
for i in range(1, n_open+1):
    task = f"open-{i}"; url = f"https://github.com/o/r/pull/{1000+i}"
    backlog.append(f"- [ ] {task} - Contribution {task} {url} (repo: sample) (kind: ship) ")
    write(task, [rec(url, "open")])
n_final_tasks = n_tasks - n_open
extra = n_final - n_final_tasks
for i in range(1, n_final_tasks+1):
    task = f"fin-{i}"
    cnt = 1 + (1 if i <= extra else 0)
    rs = []
    for _ in range(cnt):
        num += 1
        rs.append(rec(f"https://github.com/o/r/pull/{num}", "merged" if num % 2 else "closed"))
    write(task, rs)
if "edge" in extras:
    # shared URL across two tasks (one final, one with error so not final)
    write("share-a", [rec("https://github.com/o/r/pull/5001", "merged")])
    write("share-b", [rec("https://github.com/o/r/pull/5001", "merged", error="read failed")])
    # retired record whose URL is still backlog-linked
    write("retired-a", [rec("https://github.com/o/r/pull/5002", "open",
        retired={"actor": "captain", "reason": "repo deleted", "at": NOW})])
    backlog.append("- [ ] retired-a - Gone https://github.com/o/r/pull/5002 (repo: sample) (kind: ship) ")
    # backlog-only link with no record
    backlog.append("- [ ] linkonly - Link only https://github.com/o/r/pull/5003 (repo: sample) (kind: ship) ")
    # two records for same task, same URL (duplicate) first final second open
    write("dup-a", [rec("https://github.com/o/r/pull/5004", "closed"), rec("https://github.com/o/r/pull/5004", "open")])
    # issue record final
    write("iss-a", [rec("https://github.com/o/r/issues/5005", "closed", kind="issue")])
    # prefix-named tasks: 'pfx' and 'pfx-long'
    write("pfx", [rec("https://github.com/o/r/pull/5006", "merged")])
    write("pfx-long", [rec("https://github.com/o/r/pull/5007", "merged")])
with open(os.path.join(home, "data", "backlog.md"), "w") as f:
    f.write("\n".join(backlog) + "\n")
