"""Collect Symphony's T3 snapshot locally or as a fixed, read-only SSH command."""
import json
import os
import re
import sqlite3
import subprocess
import sys
from pathlib import Path

T3 = Path.home() / ".t3"
WAKE = re.compile(r"entered Merging at status_updated_at (\d{4}-\d\d-\d\dT[\d:.]+(?:Z|[+-]\d\d:\d\d))")


def ownership(first, thread, issues, repo, prefix):
    ref = re.escape(repo) + r"#[1-9]\d*"
    if first.startswith("SYMPHONY_T3_RUN_V1"):
        marker = json.loads(first.splitlines()[0].split(" ", 1)[1])
        request_id = marker["client_request_id"]
        if not isinstance(request_id, str) or not request_id.strip() or not re.fullmatch(ref, marker["issue_ref"]):
            raise ValueError("invalid launch marker")
        return True, marker["issue_ref"]
    brief = re.match(r"BRIEF FOR: `(" + ref + r")`", first)
    if brief:
        protocol = first.partition("### Execution Protocol")[2]
        if not re.search(r'issue status ["\x27]?' + re.escape(brief[1]) + r'["\x27]? --from ["\x27]?Todo["\x27]? --to ["\x27]In Progress', protocol):
            raise ValueError("incomplete legacy brief")
        return True, brief[1]
    if (thread.get("group") or {}).get("name") != "Symphony":
        return False, None
    tag = re.escape(prefix + "-" if prefix else "#")
    match = re.match(tag + r"([1-9]\d*) · ", thread["title"])
    if match:
        return True, repo + "#" + match[1]
    refs = [repo + "#" + i["key"] for i in issues if i["tracker"] == "github"
            and i["host"] == "github.com" and i["scope"] == repo]
    return True, refs[0] if len(refs) == 1 else None


def observe(config):
    project = config["t3_project_id"]
    data = T3 / "userdata"
    remote = config.get("environment_id")
    if remote and (data / "environment-id").read_text().strip() != remote:
        raise ValueError("unexpected worker environment")
    threads = json.loads(subprocess.check_output(
        [T3 / "bin/t3", "thread", "list", "--project", project, "--json"], timeout=45))
    db = sqlite3.connect((data / "statev2.sqlite").as_uri() + "?mode=ro", uri=True)
    db.execute("BEGIN")
    observed = []
    for row in threads:
        tid = row["threadId"]
        if tid in config["exclude"] or row.get("relationshipToParent") == "subagent":
            continue
        payload, = db.execute("""
            SELECT payload_json FROM orchestration_v2_projection_threads
            WHERE thread_id=? AND project_id=? AND deleted_at IS NULL AND archived_at IS NULL
        """, (tid, project)).fetchone()
        payload = json.loads(payload)
        # CLI list includes cross-environment delegates even when parentThreadId is null.
        if payload.get("delegatedFrom"):
            continue
        repo = config["repository"]
        if ((row["createdBy"], row["creationSource"]) in {("user", "web"), ("system", "server")}
                and (row.get("group") or {}).get("name") != "Symphony"
                and not row["title"].startswith("[" + repo + "#")):
            continue
        messages = db.execute("""
            SELECT json_extract(payload_json,'$.text') FROM orchestration_v2_projection_messages
            WHERE thread_id=? AND role='user' ORDER BY created_at, message_id LIMIT 1
        """, (tid,)).fetchone()
        if not messages or not messages[0]:
            raise ValueError("missing initial message for " + tid)
        issues = [] if remote else payload.get("issues", [])
        if not isinstance(issues, list):
            raise ValueError("invalid issue observation")
        managed, ref = ownership(messages[0], row, issues, repo, config["prefix"])
        if not managed:
            continue
        entry = {k: row[k] for k in ("threadId", "title", "status", "updatedAt")}
        entry.update(worker=config["id"], managed=True, issue_ref=ref)
        if not remote:
            entry["issues"] = [{k: i[k] for k in ("tracker", "host", "scope", "key", "url")} for i in issues]
        recent = db.execute("""
            SELECT json_extract(payload_json,'$.text') FROM orchestration_v2_projection_messages
            WHERE thread_id=? AND role IN ('user','assistant') ORDER BY created_at DESC, message_id DESC LIMIT 5
        """, (tid,))
        entry["last_merging_wake_at"] = next((m[1] for text, in recent if (m := WAKE.search(text or ""))), None)
        observed.append(entry)
    db.close()
    return {"threads": observed, "listed": len(threads), "projectId": project,
            "environmentId": remote, "worker": config["id"], "repository": config["repository"]}


if __name__ == "__main__":
    if len(sys.argv) != 1 or os.environ.get("SSH_ORIGINAL_COMMAND") != "symphony-observe-v1":
        sys.exit(64)
    settings = json.loads(Path(__file__).with_name("worker.json").read_text())
    if not settings.get("environment_id"):
        sys.exit(65)
    print(json.dumps(observe(settings)))
