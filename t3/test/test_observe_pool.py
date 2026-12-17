import sys
import unittest
from unittest.mock import patch

from test_reconcile import r


class ObservePool(unittest.TestCase):
    def test_single_plan_read_preserves_both_workers_wake_evidence(self):
        workers = [{"id": "ming"}, {"id": "kang", "environment_id": "remote"}]
        config = {"t3": {"workers": workers, "repository": "org/repo", "thread_title_prefix": "K"}}
        local = {"issue_ref": "org/repo#1", "last_merging_wake_at": None}
        remote = {"issue_ref": "org/repo#2", "last_merging_wake_at": "2026-12-17T10:00:00Z"}
        with patch.dict(sys.modules, yaml=unittest.mock.Mock()), \
             patch.object(r, "WORKFLOW") as workflow, patch.dict(r.SETTINGS, exclude=[]), \
             patch.object(r, "run", return_value=[{"environmentId": "remote", "status": "reachable"}]), \
             patch.object(r, "observe", return_value={"threads": [local]}), \
             patch.object(r, "observe_remote", return_value={"threads": [remote]}), \
             patch.object(r, "symphony", return_value={"actions": []}) as cli:
            sys.modules["yaml"].safe_load.return_value = config
            workflow.read_text.return_value = ""
            _, snapshot = r.plan()
        cli.assert_called_once_with("plan", "--threads", "-", snapshot=snapshot)
        self.assertEqual([t["last_merging_wake_at"] for t in snapshot["threads"]],
                         [None, "2026-12-17T10:00:00Z"])
