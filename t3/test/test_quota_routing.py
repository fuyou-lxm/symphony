"""Exercise the real ticket path with simulated T3 history and no external sends."""
from contextlib import closing, redirect_stdout
from io import StringIO
import json
import os
from pathlib import Path
import shlex
import sqlite3
import tempfile
import unittest
from unittest.mock import patch

from test_reconcile import r


class QuotaRouting(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.db = self.home / "userdata/statev2.sqlite"
        self.db.parent.mkdir()
        self.now = 1800000000
        self.backup = dict(providerInstanceId="codex", model="backup", options={})
        self.cache = self.home / "neon-quota.json"
        self.work = [dict(action="resume", worker="ming", issue_ref="org/repo#1",
                          tool_calls=[dict(tool="t3_thread_send", arguments={"message": "data"})])]
        self.plan = (dict(actions=self.work, summary={}), dict(unavailableWorkers=[], threads=[]))
        for context in (patch.multiple(r, T3=self.home, STATE=self.home, CONTROLLER="control",
                                      SETTINGS={"executorFallback": self.backup}, old_enabled=lambda: False,
                                      busy=lambda: False, notify=lambda items: None, plan=lambda: self.plan),
                        patch.object(r.time, "time", side_effect=lambda: self.now),
                        patch.dict(os.environ, T3CODE_THREAD_ID="control")):
            context.start()
            self.addCleanup(context.stop)
        with closing(sqlite3.connect(self.db)) as db:
            db.executescript("""
                CREATE TABLE orchestration_v2_projection_runs
                  (thread_id,run_id PRIMARY KEY,status,provider_instance_id,payload_json);
                CREATE TABLE orchestration_v2_projection_turn_items
                  (thread_id,run_id,node_id,type,status,updated_at,payload_json);
            """)

    def iso(self, seconds):
        return r.datetime.fromtimestamp(self.now + seconds).astimezone().isoformat()

    def failure(self, run="other", model="gemini-4-neon", provider="antigravity",
                kind="usage_limit", seconds=600, node="root", observed=0):
        data = dict(rootNodeId="root", modelSelection=dict(model=model))
        failure = {"class": kind, "resetAt": self.iso(seconds) if seconds is not None else None}
        with closing(sqlite3.connect(self.db)) as db, db:
            db.execute("INSERT INTO orchestration_v2_projection_runs VALUES (?,?,?,?,?)",
                       ("child", run, "failed", provider, json.dumps(data)))
            db.execute("INSERT INTO orchestration_v2_projection_turn_items VALUES (?,?,?,?,?,?,?)",
                       ("child", run, node, "error", "failed", self.iso(observed), json.dumps(dict(failure=failure))))

    def test_one_hundred_direct_routes_and_exact_reset(self):
        self.failure()
        with patch.object(r, "run", return_value={"threadId": "control", "runId": "1"}) as send:
            for _ in range(100):
                status = r.tick(True)
                self.assertEqual(status["plannedExecutor"], "backup")
                self.assertEqual(status["routing"]["remainingSeconds"], 600)
                self.assertEqual(status["routing"]["source"], "t3_database")
                self.assertNotIn(b"gemini-4-neon", send.call_args.args[1])
                ticket = next(self.home.glob("check-*.json")).stem[6:]
                result = r.inspect_plan(ticket)
                self.assertEqual(result["executor"], self.backup)
                self.assertNotIn("fallbackCommand", result)
                with redirect_stdout(StringIO()):
                    r.claim(shlex.split(result["claimCommand"])[-1])
            self.assertEqual(send.call_count, 100)
            self.now += 600
            self.assertEqual(r.tick(True)["plannedExecutor"], "gemini-4-neon")

    def test_changed_backup_and_unavailable_database(self):
        self.failure()
        self.assertEqual(r.selected_executor({}), self.backup)
        self.db.unlink()
        self.backup["model"] = "new-backup"
        status = {}
        self.assertEqual(r.selected_executor(status)["model"], "new-backup")
        self.assertEqual(status["routing"]["source"], "local_cache")
        self.assertFalse(self.db.exists())
        self.now += 601
        self.assertEqual(r.selected_executor(), r.NEON)

    def test_scope_and_non_quota_errors(self):
        self.failure("carbon", model="gemini-4-carbon")
        self.failure("elsewhere", provider="other")
        self.failure("timeout", kind="provider_error")
        self.failure("nested", node="other")
        self.failure("old", seconds=-1, observed=-3600)
        self.assertEqual(r.selected_executor(), r.NEON)

    def test_unknown_reset_is_bounded_from_observation(self):
        self.failure(seconds=None, observed=-1799)
        self.assertEqual(r.selected_executor({}), self.backup)
        self.now += 1
        self.assertEqual(r.selected_executor(), r.NEON)

    def test_inspection_rechecks_new_quota_without_extending_ticket(self):
        with patch.object(r, "run", return_value={"threadId": "control", "runId": "1"}):
            r.wake(self.work)
        check = next(self.home.glob("check-*.json"))
        batch = json.loads(check.read_text())
        batch["extraGuard"] = True
        check.write_text(json.dumps(batch))
        self.failure()
        result = r.inspect_plan(check.stem[6:])
        token = shlex.split(result["claimCommand"])[-1]
        self.assertEqual(result["executor"], self.backup)
        self.assertEqual(json.loads((self.home / (token + ".json")).read_text()), dict(batch, executor=self.backup))
        with self.assertRaises(FileNotFoundError):
            r.inspect_plan(check.stem[6:])

    def test_structured_failure_only_authorizes_matching_run(self):
        ticket = "f" * 32
        r.write_json(ticket + ".json", dict(actions=self.work, expires=self.now + 150))
        row = dict(threadId="child", parentThreadId="control", relationshipToParent="subagent", runCount=1,
                   status="failed", activeRunId=None, pendingRequestCount=0, latestRunId="current", **r.NEON)
        message = dict(runId="current", role="user", text="Run once: " + r.route_command("--execute", ticket))
        self.failure("unrelated")
        with patch.object(r, "run", return_value=dict(thread=row, messages=[message])):
            with self.assertRaises(RuntimeError):
                r.prepare_fallback(ticket, "child")
            self.failure("current")
            with patch.object(Path, "rename", side_effect=OSError("transfer interrupted")), self.assertRaises(OSError):
                r.prepare_fallback(ticket, "child")
            self.assertEqual(json.loads(self.cache.read_text())["until"], self.now + 600)
            self.assertEqual(r.prepare_fallback(ticket, "child")["executor"], self.backup)

    def test_no_work_never_queries_quota(self):
        self.work.clear()
        with patch.object(r, "t3_quota") as query:
            self.assertEqual(r.tick(True)["status"], "noop")
            query.assert_not_called()

    def test_structured_deadline_corrects_old_same_run_cache(self):
        self.failure(seconds=120)
        r.write_json(self.cache.name, dict(primary=r.NEON, backup=self.backup, until=self.now + 900,
                                         failure=dict(threadId="child", runId="other")))
        status = {}
        self.assertEqual(r.selected_executor(status), self.backup)
        self.assertEqual(status["routing"]["remainingSeconds"], 120)
        self.now += 120
        self.assertEqual(r.selected_executor(), r.NEON)

    def test_legacy_cache_survives_backup_change_with_missing_schema(self):
        r.write_json(self.cache.name, dict(primary=r.NEON, backup={"model": "old"}, until=self.now + 120))
        with closing(sqlite3.connect(self.db)) as db:
            db.execute("DROP TABLE orchestration_v2_projection_turn_items")
        self.assertEqual(r.selected_executor(), self.backup)
        self.now += 120
        self.assertEqual(r.selected_executor(), r.NEON)
