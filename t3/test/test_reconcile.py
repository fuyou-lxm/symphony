"""Run with /usr/bin/python3 -B t3/test/test_reconcile.py. No live T3 calls."""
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
        ctx = patch.multiple(r, STATE=self.state, old_enabled=lambda: False,
                             run=lambda cmd, stdin, timeout: {"threadId": "test", "runId": "test"})
        ctx.start()
        self.addCleanup(ctx.stop)
        self.work = [{"issue_ref": "test#1", "tool_calls": []}]
        self.ticket = "a" * 32
        r.write_json(self.ticket + ".json", {"expires": r.time.time() + 180, "actions": self.work})

    def test_primary(self):
        prompt = r.controller_prompt(self.ticket, False)
        self.assertIn(json.dumps(r.FREE), prompt)
        self.assertIn(json.dumps(r.BACKUP), prompt)
        self.assertIn("--fallback " + self.ticket, prompt)
        self.assertIn("Never fall back on a pending wait", prompt)
        self.assertEqual(r.wake(self.work), r.FREE["model"])

    def test_unclaimed(self):
        with redirect_stdout(StringIO()) as out:
            r.fallback(self.ticket)
        new = out.getvalue().split()[-1]
        with self.assertRaises(FileNotFoundError):
            r.claim(self.ticket)
        with redirect_stdout(StringIO()) as out:
            r.claim(new)
        self.assertEqual(json.loads(Path(out.getvalue().strip()).read_text())["actions"], self.work)
        with self.assertRaises(FileNotFoundError):
            r.claim(new)

    def test_claimed_replan_once(self):
        with redirect_stdout(StringIO()) as out:
            r.claim(self.ticket)
            r.fallback(self.ticket)
        self.assertIn("STOP", out.getvalue())
        self.assertFalse(r.use_backup([{"issue_ref": "test#2"}]))
        self.assertNotIn("--fallback", r.controller_prompt(self.ticket, True))
        self.assertEqual(r.wake(self.work), r.BACKUP["model"])
        self.assertEqual(r.wake(self.work), r.FREE["model"])

    def test_expired_or_disabled(self):
        with patch.object(r, "old_enabled", return_value=True), self.assertRaises(ValueError):
            r.fallback(self.ticket)
        with patch.object(r.time, "time", return_value=1e12), self.assertRaises(RuntimeError):
            r.fallback(self.ticket)
        self.assertEqual(list(self.state.iterdir()), [])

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

        def execute(cmd, ok=True):
            result = subprocess.run(shlex.split(cmd), capture_output=True, text=True,
                                    env={**os.environ, "HOME": str(home)})
            self.assertEqual(result.returncode == 0, ok, result.stderr)
            return result.stdout.strip()

        for claimed in (False, True):
            ticket = str(int(claimed)) * 32
            (state / (ticket + ".json")).write_text(json.dumps({"expires": r.time.time() + 180,
                                                                "actions": self.work}))
            prompt = r.controller_prompt(ticket, False)
            first = prompt.split("Run once: ")[1].splitlines()[0]
            fail = next(line for line in prompt.splitlines() if " --fallback " in line)
            if claimed:
                execute(first)
                self.assertTrue(execute(fail).startswith("STOP"))
                self.assertEqual(json.loads((state / "backup-next.json").read_text())["issues"], ["test#1"])
            else:
                backup = execute(fail)
                execute(first, False)
                self.assertEqual(json.loads(Path(execute(backup)).read_text())["actions"], self.work)
                execute(backup, False)

    def test_race(self):
        with redirect_stdout(StringIO()), ThreadPoolExecutor(2) as pool:
            free = pool.submit(r.claim, self.ticket)
            backup = pool.submit(r.fallback, self.ticket)
            backup.result()
            if free.exception():
                self.assertIsInstance(free.exception(), FileNotFoundError)
                replacement, = self.state.glob("?" * 32 + ".json")
                r.claim(replacement.stem)
        self.assertEqual(len(list(self.state.glob("claimed-*.json"))), 1)
        self.assertFalse(list(self.state.glob("?" * 32 + ".json")))


if __name__ == "__main__":
    unittest.main()
