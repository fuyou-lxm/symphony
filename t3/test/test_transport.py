import json
import os
import subprocess
import tempfile
import unittest
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
from unittest.mock import patch

from test_reconcile import r


class Transport(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.state = Path(tmp.name)
        self.backup = dict(providerInstanceId="codex", model="gpt-6.1-sol", options={"reasoningEffort": "high"})
        ctx = patch.multiple(r, STATE=self.state, SETTINGS={"executorFallback": self.backup},
                             old_enabled=lambda: False)
        ctx.start()
        self.addCleanup(ctx.stop)
        self.ticket = 'a' * 32
        self.work = [dict(action="resume", issue_ref="org/repo#1", worker="ming", thread_id="lead",
                          client_request_id="test", tool_calls=[dict(tool="t3_thread_send", arguments=dict(
                              mode="queue", clientRequestId="test", threadId="lead", message="payload"*5000))])]
        self.batch = dict(expires=r.time.time()+180, actions=self.work)
        r.write_json(self.ticket + ".json", self.batch)

    def test_no_acp_does_not_consume_plan(self):
        with patch.object(r, "require_executor", return_value=r.NEON), patch.dict(os.environ, {}, clear=True), \
                self.assertRaises(RuntimeError):
            r.execute_ticket(self.ticket)
        self.assertTrue((self.state / (self.ticket + ".json")).exists())

    def test_acp_uses_stdin_once(self):
        env = dict(T3_ACP_MCP_NODE="standalone-t3", T3_ACP_MCP_ENTRYPOINT="", T3_ACP_MCP_ENDPOINT="local", T3_ACP_MCP_AUTHORIZATION="test")
        with patch.object(r, "require_executor", return_value=r.NEON), patch.dict(os.environ, env), \
                patch.object(subprocess, "run") as invoke:
            r.execute_ticket(self.ticket)
            self.assertEqual(json.loads(invoke.call_args.kwargs["input"]), self.batch)
            self.assertEqual(Path(invoke.call_args.args[0][0]).name, "node")
            self.assertNotIn("payload", str(invoke.call_args.args))
            with self.assertRaises(FileNotFoundError):
                r.execute_ticket(self.ticket)
            invoke.assert_called_once()

    def test_codex_executes_generated_prompt_without_interpreting_data(self):
        with patch.object(r, "require_executor", return_value=self.backup), redirect_stdout(StringIO()) as out:
            r.execute_ticket(self.ticket)
        prompt = r.controller_prompt(self.ticket, self.backup)
        code = prompt[prompt.index("const r ="):prompt.index("End of code.")].replace("COMMAND", '"mock"')
        program = """
        const tools = {
          exec_command: async () => ({exit_code:0,output:require('fs').readFileSync(0,'utf8')}),
          mcp__t3_code__t3_thread_send: async args => {
            if(args.message!=='payload'.repeat(5000)) throw Error('corruption')
            return {structuredContent:{delivery:'started',threadId:'lead',messageId:'m',runId:'run',status:'running'}}
          }
        }
        const text = data => console.log(JSON.stringify(data))
        ;(async()=>{""" + code + "})()"
        result = subprocess.run(["node", "-e", program], input=out.getvalue(), text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr[:400])
        self.assertNotIn("payload", result.stdout)
        self.assertEqual(len(json.loads(result.stdout)["completed"]), 1)
