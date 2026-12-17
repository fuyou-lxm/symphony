"""Quota fallback preserves the unclaimed plan and the original QA boundary."""
from contextlib import redirect_stdout
from io import StringIO
import json
import os
from pathlib import Path
import shlex
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
with patch.object(Path, "read_text", return_value='{"controller":"test"}'):
    import reconcile as r


class ExecutorFallback(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.state = Path(tmp.name)
        self.backup = {"providerInstanceId": "codex", "model": "gpt-6.1-sol",
                       "options": {"reasoningEffort": "high"}}
        self.patch = patch.multiple(r, STATE=self.state, T3=self.state, CONTROLLER="controller", old_enabled=lambda: False,
                                    SETTINGS={"executorFallback": self.backup})
        self.patch.start()
        self.addCleanup(self.patch.stop)
        env = patch.dict(os.environ, T3CODE_THREAD_ID="controller")
        env.start()
        self.addCleanup(env.stop)
        self.ticket = "a" * 32
        self.path = self.state / (self.ticket + ".json")
        self.work = [dict(action="resume", tool_calls=[dict(tool="t3_thread_send", arguments={"message": "data"})])]
        self.batch = {"expires": r.time.time() + 180, "actions": self.work}
        self.path.write_text(json.dumps(self.batch))
        self.failure = {
            "thread": dict(threadId="neon-child", parentThreadId="controller", relationshipToParent="subagent",
                           runCount=1, latestRunId="run-1", status="failed", activeRunId=None,
                           pendingRequestCount=0, pendingBackgroundTasks=[],
                           providerInstanceId="antigravity", model="gemini-4-neon"),
            "messages": [dict(role="user", runId="run-1",
                              text="Run once: " + r.route_command("--claim", self.ticket)),
                         dict(role="assistant", runId="run-1", text="Individual quota reached. Resets in 3h.")]
        }

    def transfer(self):
        with patch.object(r, "run", return_value=self.failure):
            return r.prepare_fallback(self.ticket, "neon-child")

    def test_transfer_preserves_plan_expiry_and_records_failure(self):
        result = self.transfer()
        token = shlex.split(result["claimCommand"])[-1]
        batch = json.loads((self.state / (token + ".json")).read_text())
        self.assertEqual(batch["actions"], self.work)
        self.assertEqual(batch["expires"], self.batch["expires"])
        self.assertEqual(batch["executor"], self.backup)
        self.assertEqual(batch["fallbackFrom"], dict(threadId="neon-child", runId="run-1"))
        self.assertEqual(result["executor"], self.backup)
        self.assertFalse(self.path.exists())
        with self.assertRaises(FileNotFoundError):
            self.transfer()
        self.ticket = token
        with self.assertRaises(RuntimeError):
            self.transfer()

    def test_confirmed_quota_skips_neon_until_reset(self):
        now = int(r.time.time())
        self.failure["thread"]["updatedAt"] = r.datetime.fromtimestamp(now).astimezone().isoformat()
        self.failure["messages"][-1]["text"] = (
            "⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 3h16m47s.")
        self.transfer()
        self.assertEqual(r.selected_executor(), self.backup)
        with patch.object(r, "run", return_value={"threadId": "controller", "runId": "2"}) as send:
            r.wake(self.work, r.selected_executor())
        prompt = send.call_args.args[1].decode()
        self.assertNotIn("ONE AUTHORIZED FALLBACK", prompt)
        ticket = next(self.state.glob("check-*.json")).stem[6:]
        inspection = r.inspect_plan(ticket)
        self.assertEqual(inspection["executor"], self.backup)
        self.assertNotIn("fallbackCommand", inspection)
        with patch.object(r.time, "time", return_value=now+11807):
            self.assertEqual(r.selected_executor(), r.NEON)

    def test_no_cooldown_from_untrusted_or_invalid_duration(self):
        for message in ["HTTP 429", "Resets in 1h.", "Individual quota reached. Resets in 99h.",
                        "Example: Individual quota reached. Resets in 5m."]:
            self.assertIsNone(r.quota_reset([message], "2026-12-17T10:00:00Z"))
        self.assertIsNone(r.quota_reset(["Individual quota reached. Resets in 5m."], None))

    def test_damaged_cache_or_invalid_timestamp_does_not_block_dispatch(self):
        for data in ["{", "null", '{"until":"never"}']:
            (self.state / "neon-quota.json").write_text(data)
            self.assertEqual(r.selected_executor(), r.NEON)
        self.failure["thread"]["updatedAt"] = "bad"
        self.assertEqual(self.transfer()["executor"], self.backup)
        self.assertEqual(r.selected_executor(), self.backup)

    def test_rejects_busy_unrelated_or_reused_child(self):
        for change in (dict(status="waiting"), dict(status="completed"), dict(activeRunId="active"),
                       dict(parentThreadId="other"), dict(relationshipToParent="fork"), dict(runCount=2),
                       dict(providerInstanceId="codex"), dict(model="gemini-4-carbon"),
                       dict(pendingBackgroundTasks=[1]), dict(pendingRequestCount=1),
                       dict(pendingQuestionRequestIds=["question"])):
            with self.subTest(change=change):
                failure = dict(self.failure, thread=dict(self.failure["thread"], **change))
                with patch.object(r, "run", return_value=failure), self.assertRaises(RuntimeError):
                    r.prepare_fallback(self.ticket, "neon-child")
                self.assertTrue(self.path.exists())

    def test_only_explicit_current_run_quota_matches(self):
        for text in ("HTTP 429", "timeout", "authentication failed", "capacity unavailable", ""):
            self.failure["messages"][-1]["text"] = text
            with self.subTest(text=text), self.assertRaises(RuntimeError):
                self.transfer()
        self.failure["messages"][-1].update(text="Individual quota reached", runId="older-run")
        with self.assertRaises(RuntimeError):
            self.transfer()
        self.failure["messages"][-1].update(runId="run-1", role="user")
        with self.assertRaises(RuntimeError):
            self.transfer()

    def test_wrong_ticket_claimed_expired_or_disabled_never_transfers(self):
        self.failure["messages"][0]["text"] += "wrong-ticket"
        with self.assertRaises(RuntimeError):
            self.transfer()
        self.failure["messages"][0]["text"] = "Run once: " + r.route_command("--claim", self.ticket)
        for guard in (patch.object(r.time, "time", return_value=self.batch["expires"]),
                      patch.object(r, "old_enabled", return_value=True)):
            with guard, self.assertRaises(RuntimeError):
                self.transfer()
        with redirect_stdout(StringIO()):
            r.claim(self.ticket)
        with self.assertRaises(FileNotFoundError):
            self.transfer()

    def test_only_controller_may_transfer(self):
        for tid in ("neon-child", "codex-child", "unrelated", ""):
            with patch.dict(os.environ, T3CODE_THREAD_ID=tid), self.assertRaises(RuntimeError):
                self.transfer()

    def test_backup_cannot_claim_primary_or_neon_claim_backup(self):
        child = dict(threadId="codex-child", parentThreadId="controller", relationshipToParent="subagent",
                     activeRunId="active", providerInstanceId="codex", model="gpt-6.1-sol")
        with patch.dict(os.environ, T3CODE_THREAD_ID="codex-child"):
            with patch.object(r, "run", return_value={"thread": child}), self.assertRaises(RuntimeError):
                r.require_executor(self.ticket)
        result = self.transfer()
        token = shlex.split(result["claimCommand"])[-1]
        with patch.dict(os.environ, T3CODE_THREAD_ID="codex-child"):
            with patch.object(r, "run", return_value={"thread": child}):
                r.require_executor(token)
            wrong = dict(child, providerInstanceId="antigravity", model="gemini-4-neon")
            with patch.object(r, "run", return_value={"thread": wrong}), self.assertRaises(RuntimeError):
                r.require_executor(token)
        with redirect_stdout(StringIO()):
            r.claim(token)
        with self.assertRaises(FileNotFoundError):
            r.require_executor(token)

    def test_qa_is_not_consumed_until_backup_claim(self):
        qa = dict(action="qa_ready", issue_ref="org/repo#1", worker="ming", claim_id="b" * 64, tool_calls=[])
        self.batch["actions"] = [qa]
        self.path.write_text(json.dumps(self.batch))
        with patch.object(r, "claim_qa", return_value=qa) as consume:
            result = self.transfer()
            consume.assert_not_called()
            token = shlex.split(result["claimCommand"])[-1]
            with redirect_stdout(StringIO()):
                r.claim(token)
            consume.assert_called_once_with(qa, self.batch["expires"])
            with self.assertRaises(FileNotFoundError):
                self.transfer()
            self.assertEqual(consume.call_count, 1)

    def test_inspection_and_prompt_expose_configured_backup_only(self):
        self.path.rename(self.state / ("check-" + self.ticket + ".json"))
        result = r.inspect_plan(self.ticket)
        self.assertIn(" --fallback ", result["fallbackCommand"])
        self.assertNotIn("data", json.dumps(result))
        prompt = r.controller_prompt(self.ticket)
        self.assertIn(json.dumps(self.backup), prompt)
        self.assertIn("--failed-thread", prompt)
        self.assertIn("generic HTTP 429", prompt)
        self.assertIn("mod.exports(batch,", prompt)
        with patch.object(r, "SETTINGS", {}):
            self.assertNotIn("ONE AUTHORIZED FALLBACK", r.controller_prompt(self.ticket))
        with patch.object(r, "SETTINGS", {"executorFallback": {"model": "invalid"}}), self.assertRaises(ValueError):
            r.executor_fallback()

    def test_cli_transfers_then_checks_backup_before_claim(self):
        argv = ["reconcile.py", "--fallback", self.ticket, "--failed-thread", "neon-child"]
        with patch.object(sys, "argv", argv), patch.object(r, "run", return_value=self.failure), \
                redirect_stdout(StringIO()) as out:
            r.main()
        result = json.loads(out.getvalue())
        token = shlex.split(result["claimCommand"])[-1]
        child = dict(threadId="codex-child", parentThreadId="controller", relationshipToParent="subagent",
                     activeRunId="active", providerInstanceId="codex", model="gpt-6.1-sol")
        with patch.dict(os.environ, T3CODE_THREAD_ID="codex-child"), \
                patch.object(sys, "argv", ["reconcile.py", "--claim", token]), \
                patch.object(r, "run", return_value={"thread": child}), redirect_stdout(StringIO()) as out:
            r.main()
        self.assertEqual(json.loads(Path(out.getvalue().strip()).read_text())["actions"], self.work)


if __name__ == "__main__":
    unittest.main()
