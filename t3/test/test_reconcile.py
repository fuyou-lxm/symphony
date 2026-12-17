"""Run with /usr/bin/python3 -B -m unittest discover -s t3/test -p 'test*reconcile.py'."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import redirect_stdout
from io import StringIO
import json
import os
import shlex
import sqlite3
import subprocess
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
with patch.object(Path, "read_text", return_value='{"controller":"test"}'):
    import reconcile as r


class Routing(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.state = Path(tmp.name)
        ctx = patch.multiple(r, STATE=self.state, old_enabled=lambda: False)
        ctx.start()
        self.addCleanup(ctx.stop)
        self.work = [dict(action="resume", issue_ref="org/repo#1", worker="ming",
                          tool_calls=[dict(tool="t3_thread_send", arguments={"message": "private payload"})])]
        self.ticket = "a" * 32
        self.batch = {"expires": r.time.time() + 180, "actions": self.work}
        self.pending = self.state / ("check-" + self.ticket + ".json")
        self.pending.write_text(json.dumps(self.batch))

    def test_flash_then_neon(self):
        self.pending.unlink()
        with patch.object(r, "run", return_value={"threadId": "test", "runId": "1"}) as send:
            self.assertEqual(r.wake(self.work), "1")
        cmd, stdin = send.call_args.args
        self.assertEqual(cmd[1:], ["thread", "send", "test", "-", "--json"])
        prompt = stdin.decode()
        self.assertIn(json.dumps({"providerInstanceId": "antigravity", "model": "gemini-4-neon",
                                  "options": {"thought_level": "high"}}), prompt)
        self.assertIn("--inspect ", prompt)
        self.assertNotIn("--claim ", prompt)
        self.assertNotIn("private payload", prompt)
        self.assertNotIn("--fallback", prompt)
        self.assertNotIn("claudeAgent", prompt)
        ticket = next(self.state.glob("check-*.json")).stem[6:]
        with self.assertRaises(FileNotFoundError):
            r.claim(ticket)
        data = r.inspect_plan(ticket)
        self.assertEqual(data["status"], "ready")
        self.assertEqual(data["actions"], [{"action": "resume", "issue_ref": "org/repo#1", "worker": "ming"}])
        self.assertNotIn("private payload", json.dumps(data))
        self.assertFalse(self.pending.exists())
        with self.assertRaises(FileNotFoundError):
            r.inspect_plan(ticket)
        new = shlex.split(data["claimCommand"])[-1]
        self.assertNotEqual(new, ticket)
        with redirect_stdout(StringIO()) as out:
            r.claim(new)
        self.assertEqual(json.loads(Path(out.getvalue().strip()).read_text())["actions"], self.work)
        with self.assertRaises(FileNotFoundError):
            r.claim(new)

    def test_no_work_or_report_never_wakes(self):
        self.pending.unlink()
        for work in ([], [dict(action="report", issue_ref="org/repo#1", reason="hold", tool_calls=[])]):
            with patch.object(r, "plan", return_value=({"actions": work, "summary": {}},
                                                       {"unavailableWorkers": [], "threads": []})), \
                    patch.object(r, "notify"), patch.object(r, "busy", return_value=False), patch.object(r, "wake") as wake:
                self.assertEqual(r.tick(True)["status"], "noop")
                wake.assert_not_called()
            self.pending.write_text(json.dumps(dict(self.batch, actions=work)))
            self.assertEqual(r.inspect_plan(self.ticket), {"status": "noop", "actions": []})
            self.assertFalse(self.pending.exists())

    def test_defer_both_stages_and_expire(self):
        self.assertEqual(r.tick(True), {"status": "deferred"})
        data = r.inspect_plan(self.ticket)
        self.assertEqual(r.tick(True), {"status": "deferred"})
        token = shlex.split(data["claimCommand"])[-1]
        with patch.object(r.time, "time", return_value=self.batch["expires"]), self.assertRaises(RuntimeError):
            r.claim(token)
        self.assertFalse(list(self.state.iterdir()))

    def test_flash_cannot_consume_qa_attempt(self):
        qa = dict(action="qa_ready", issue_ref="org/repo#2", worker="ming", claim_id="a"*64, tool_calls=[])
        with patch.object(r, "qa_inbox", return_value=self.state), patch.object(r, "claim_qa") as consume:
            self.pending.write_text(json.dumps(dict(self.batch, actions=[qa, *self.work])))
            with self.assertRaises(ValueError):
                r.inspect_plan(self.ticket)
            self.pending.write_text(json.dumps(dict(self.batch, actions=[qa])))
            data = r.inspect_plan(self.ticket)
            self.assertEqual(data["actions"], [dict(action="qa_ready", issue_ref="org/repo#2", worker="ming")])
            self.assertNotIn(qa["claim_id"], json.dumps(data))
            consume.assert_not_called()

    def test_expired_or_disabled(self):
        for guard in (patch.object(r, "old_enabled", return_value=True),
                      patch.object(r.time, "time", return_value=self.batch["expires"])):
            with guard, self.assertRaises(RuntimeError):
                r.inspect_plan(self.ticket)
        with self.assertRaises(ValueError):
            r.inspect_plan("../test")
        self.assertFalse(list(self.state.glob("?"*32+".json")))

    def test_busy_drift_and_route(self):
        idle = dict(status="completed", activeRunId=None, pendingRequestCount=0, archived=False,
                    providerInstanceId="claudeAgent", model="group/auto-deepseek-v4-1-flash[1m]")
        self.assertFalse(r.controller_busy(idle))
        for props in (dict(model="gemini-4-neon"), dict(providerInstanceId="other")):
            with self.assertRaises(RuntimeError):
                r.controller_busy(dict(idle, **props))
        for props in (dict(activeRunId="active"), dict(pendingQuestionRequestIds=["q"]),
                      dict(pendingBackgroundTasks=[1]), dict(snoozed=True)):
            self.assertTrue(r.controller_busy(dict(idle, **props)))

    def test_actionable_route_observed(self):
        self.pending.unlink()
        with patch.object(r, "plan", return_value=({"actions": self.work, "summary": {}},
                                                   {"unavailableWorkers": [], "threads": []})), \
                patch.object(r, "notify"), patch.object(r, "busy", return_value=False), \
                patch.object(r, "run", return_value={"threadId": "test", "runId": "1"}):
            status = r.tick(True)
        self.assertEqual(status["status"], "sent")
        self.assertEqual(status["requestedController"], "group/auto-deepseek-v4-1-flash[1m]")
        self.assertEqual(status["plannedExecutor"], "gemini-4-neon")
        self.assertEqual(status["controllerRunId"], "1")

    def test_commands_from_prompt(self):
        home = self.state
        cfg = home / ".config/symphony-t3/poweragent"
        state = cfg / "reconcile"
        state.mkdir(parents=True)
        (cfg / "reconcile.json").write_text(json.dumps({"controller": "test", "scheduledTaskId": "old"}))
        dbdir = home / ".t3/userdata"
        dbdir.mkdir(parents=True)
        with sqlite3.connect(dbdir / "statev2.sqlite") as db:
            db.executescript("CREATE TABLE scheduled_tasks (task_id,thread_id,enabled);"
                             "INSERT INTO scheduled_tasks VALUES ('old','test',0);")

        t3 = home / ".t3/bin/t3"
        t3.parent.mkdir()
        executor = dict(threadId="neon", parentThreadId="test", relationshipToParent="subagent",
                        activeRunId="1", providerInstanceId="antigravity", model="gemini-4-neon")
        t3.write_text("#!/bin/sh\ncat <<'END'\n" + json.dumps({"thread": executor}) + "\nEND\n")
        t3.chmod(0o700)

        acp = home / "mock-acp.cjs"
        acp.write_text("""
            const args = JSON.parse(require("fs").readFileSync(0, "utf8"));
            if (process.argv[3] !== "t3_thread_send" || args.message !== "private payload") process.exit(1);
            console.log(JSON.stringify({structuredContent:{delivery:"started",threadId:"lead",messageId:"m",runId:"run",status:"running"}}));
        """)
        def execute(cmd, ok=True, tid="neon"):
            result = subprocess.run(shlex.split(cmd), capture_output=True, text=True,
                                    env={**os.environ, "HOME": str(home), "T3CODE_THREAD_ID": tid,
                                         "T3_ACP_MCP_NODE": "node", "T3_ACP_MCP_ENTRYPOINT": str(acp),
                                         "T3_ACP_MCP_ENDPOINT": "mock", "T3_ACP_MCP_AUTHORIZATION": "mock"})
            self.assertEqual(result.returncode == 0, ok, result.stderr)
            return result.stdout.strip()

        self.work[0].update(thread_id="lead", client_request_id="test")
        self.work[0]["tool_calls"][0]["arguments"].update(mode="queue", clientRequestId="test", threadId="lead")
        self.pending.write_text(json.dumps(self.batch))
        self.pending.rename(state / self.pending.name)
        first = next(line for line in r.controller_prompt(self.ticket).splitlines() if " --inspect " in line)
        result = json.loads(execute(first))
        self.assertEqual(result["status"], "ready")
        execute(first, False)
        execute(result["claimCommand"], False, "test")
        execute(result["claimCommand"], False, "another")
        receipt = json.loads(execute(result["claimCommand"]))
        self.assertEqual(receipt["completed"][0]["threadId"], "lead")
        claimed = state / ("claimed-" + shlex.split(result["claimCommand"])[-1] + ".json")
        self.assertEqual(json.loads(claimed.read_text()), self.batch)
        execute(result["claimCommand"], False)

    def test_unrelated_agent_cannot_claim(self):
        child = dict(threadId="child", parentThreadId="test", relationshipToParent="subagent",
                     activeRunId="1", providerInstanceId="antigravity", model="gemini-4-neon")
        with patch.dict(os.environ, T3CODE_THREAD_ID="child"):
            for change in (dict(parentThreadId="other"), dict(relationshipToParent="fork"), dict(activeRunId=None),
                           dict(providerInstanceId="claudeAgent"), dict(model="gemini-4-carbon")):
                with patch.object(r, "run", return_value={"thread": dict(child, **change)}), self.assertRaises(RuntimeError):
                    r.require_executor()

    def test_race(self):
        with ThreadPoolExecutor(2) as pool:
            attempts = [pool.submit(r.inspect_plan, self.ticket) for _ in range(2)]
        self.assertEqual(sum(isinstance(a.exception(), FileNotFoundError) for a in attempts), 1)
        token, = self.state.glob("?" * 32 + ".json")
        with redirect_stdout(StringIO()), ThreadPoolExecutor(2) as pool:
            attempts = [pool.submit(r.claim, token.stem) for _ in range(2)]
        self.assertEqual(sum(isinstance(a.exception(), FileNotFoundError) for a in attempts), 1)
        self.assertEqual(len(list(self.state.glob("claimed-*.json"))), 1)
        self.assertFalse(list(self.state.glob("?" * 32 + ".json")))


if __name__ == "__main__":
    unittest.main()
