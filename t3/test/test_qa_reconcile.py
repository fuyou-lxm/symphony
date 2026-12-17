"""Local QA routing tests. No real claims or T3 deliveries."""
from contextlib import redirect_stdout
from io import StringIO
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from test_reconcile import r


class QA(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        home = Path(tmp.name)
        inbox = home / "qa-inbox"
        inbox.mkdir(mode=0o700)
        self.inbox = inbox
        self.action = dict(action="qa_ready", issue_ref="org/repo#1", worker="ming", thread_id="lead",
                           client_request_id="qa:1", claim_id="a"*64, tool_calls=[])
        self.owner = dict(issue_ref="org/repo#1", worker="ming", threadId="lead", latestRunId="run",
                          status="completed", updatedAt="now", projectId="p")
        self.snapshot = dict(threads=[self.owner], unavailableWorkers=[], observedWorkers=["ming", "kang"])
        self.row = dict(self.owner, activeRunId=None, pendingRequestCount=0, pendingBackgroundTasks=[],
                        blockedOnThreadWait=False, archived=False, snoozed=False)
        self.args = dict(threadId="lead", mode="queue", message="SYMPHONY_T3_QA_V1 qa:1\nreview",
                         clientRequestId="qa:1")
        self.calls = [dict(tool="t3_thread_send", arguments=self.args)]
        self.expiry = r.time.time() + 120
        ctx = patch.multiple(r, STATE=home, WORKFLOW=home/"WORKFLOW.md", SETTINGS={"qaInbox": str(inbox)},
                             old_enabled=lambda: False, observe_pool=lambda _: (self.snapshot, None),
                             run=lambda cmd: {"thread": self.row})
        ctx.start()
        self.addCleanup(ctx.stop)
        cli = patch.object(r, "symphony", return_value={"tool_calls": self.calls})
        self.cli = cli.start()
        self.addCleanup(cli.stop)

    def test_dry_plan_only(self):
        self.cli.return_value = dict(actions=[self.action], summary={})
        self.assertEqual(r.tick(False)["actions"], ["qa_ready"])
        self.cli.assert_called_once_with("plan", "--threads", "-", "--qa-inbox", str(self.inbox),
                                         snapshot=self.snapshot)
        self.assertFalse(list(self.inbox.iterdir()))

    def test_one_shot(self):
        ticket = "b"*32
        r.write_json(ticket+".json", dict(expires=self.expiry, actions=[self.action]))
        with redirect_stdout(StringIO()) as out:
            r.claim(ticket)
        action, = json.loads(Path(out.getvalue().strip()).read_text())["actions"]
        self.assertEqual(action["tool_calls"], self.calls)
        self.assertEqual(action["latestRunId"], "run")
        with self.assertRaises(FileNotFoundError):
            r.claim(ticket)
        self.cli.assert_called_once_with("qa", "claim", "a"*64, "--threads", "-", "--qa-inbox",
                                         str(self.inbox), snapshot=self.snapshot)

    def test_incomplete_or_busy(self):
        for change in (dict(activeRunId="busy"), dict(pendingRequestCount=1), dict(waitingForInput=True),
                       dict(pendingBackgroundTasks=[1]), dict(latestRunId="other"), dict(projectId="other"),
                       dict(pendingQuestionRequestIds=[1]), dict(archived=True), dict(updatedAt="later")):
            with patch.object(r, "run", return_value={"thread": dict(self.row, **change)}):
                with self.assertRaises(RuntimeError):
                    r.claim_qa(self.action, self.expiry)
        self.snapshot["unavailableWorkers"].append("kang")
        with self.assertRaises(RuntimeError):
            r.claim_qa(self.action, self.expiry)
        self.cli.assert_not_called()

    def test_changed_after_claim(self):
        with patch.object(r, "idle_run", side_effect=["run", "new"]), self.assertRaises(RuntimeError):
            r.claim_qa(self.action, self.expiry)
        self.cli.assert_called_once()

    def test_wrong_target(self):
        self.args["threadId"] = "other"
        with self.assertRaises(RuntimeError):
            r.claim_qa(self.action, self.expiry)

    def test_opt_out_and_permissions(self):
        with patch.object(r, "SETTINGS", {}):
            self.assertIsNone(r.qa_inbox())
            self.assertFalse(r.split_actions([self.action])[0])
        self.inbox.chmod(0o755)
        with self.assertRaises(ValueError):
            r.qa_inbox()

    def test_qa_batch_is_exclusive(self):
        other = dict(action="resume", issue_ref="org/repo#2", tool_calls=[{}])
        self.cli.return_value = dict(actions=[other, self.action, dict(self.action, issue_ref="org/repo#3")],
                                     summary={})
        with patch.object(r, "busy", return_value=False), patch.object(r, "notify"), patch.object(r, "wake") as wake:
            self.assertEqual(r.tick(True)["targets"], ["org/repo#1"])
            wake.assert_called_once_with([self.action], r.NEON)
        self.cli.assert_called_once()

    def test_duplicate_owner_and_remote_owner(self):
        self.snapshot["threads"].append(dict(self.owner, worker="kang"))
        with self.assertRaises(RuntimeError):
            r.claim_qa(self.action, self.expiry)
        self.assertFalse(r.split_actions([dict(self.action, worker="kang")])[0])
        self.cli.assert_not_called()
