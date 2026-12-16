"""MCP server: protocol, tools, argument checks and background jobs, against a stub ./aemctl.

    python3 -m unittest discover -s tests -p 'test_*.py'
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

SERVER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "mcp", "aemctl_mcp.py")

STUB = r"""#!/bin/sh
echo "$*" >> "$(dirname "$0")/calls.log"
case "$1" in
  list) echo '[{"name":"dev","state":"running","ports":{"author":4502}}]' ;;
  status) echo '{"name":"'"$2"'","author":{"ready":true}}' ;;
  info) echo '{"sdk_version":"2026.10"}' ;;
  create) echo "creating $2"; sleep 1; echo "ready" ;;
  stop) echo "stopped $2" ;;
  logs) printf 'line one\nERROR boom\nline three\n' ;;
  destroy) echo "destroyed $2" ;;
  dispatcher) echo "flushed $*" ;;
  start) echo "fail on purpose" >&2; exit 3 ;;
  *) echo '{}' ;;
esac
"""


class MCPTest(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp()
        stub = os.path.join(self.root, "aemctl")
        with open(stub, "w") as f:
            f.write(STUB)
        os.chmod(stub, 0o755)
        self.p = subprocess.Popen([sys.executable, SERVER], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL, universal_newlines=True,
                                  env=dict(os.environ, AEMCTL_ROOT=self.root))
        self.n = 0
        r = self.rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                    "clientInfo": {"name": "test", "version": "1"}})
        self.assertEqual(r["result"]["protocolVersion"], "2025-06-18")
        self.assertIn("tools", r["result"]["capabilities"])
        self.p.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")

    def tearDown(self):
        self.p.stdin.close()
        self.p.wait(5)
        self.p.stdout.close()
        shutil.rmtree(self.root, ignore_errors=True)

    def rpc(self, method, params=None):
        self.n += 1
        self.p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": self.n, "method": method, "params": params or {}}) + "\n")
        self.p.stdin.flush()
        r = json.loads(self.p.stdout.readline())
        self.assertEqual(r["id"], self.n)
        return r

    def call(self, tool_name, **args):
        return self.rpc("tools/call", {"name": tool_name, "arguments": args})["result"]

    def wait_job(self, jid):
        for _ in range(50):
            j = self.call("get_job", job_id=jid)["structuredContent"]
            if j["status"] != "running":
                return j
            time.sleep(0.2)
        self.fail("job did not finish")

    def test_tools_are_listed_with_schemas(self):
        tools = {t["name"]: t for t in self.rpc("tools/list")["result"]["tools"]}
        for n in ("list_environments", "create_environment", "environment_status", "get_job", "destroy_environment"):
            self.assertIn(n, tools)
        self.assertTrue(tools["destroy_environment"]["annotations"]["destructiveHint"])
        self.assertTrue(tools["list_environments"]["annotations"]["readOnlyHint"])
        self.assertEqual(tools["create_environment"]["inputSchema"]["required"], ["name"])

    def test_read_tools(self):
        r = self.call("list_environments")
        self.assertFalse(r["isError"])
        self.assertEqual(r["structuredContent"]["environments"][0]["name"], "dev")
        self.assertTrue(self.call("environment_status", name="dev")["structuredContent"]["author"]["ready"])
        self.assertTrue(self.call("environment_status", name="nope")["isError"])
        logs = self.call("environment_logs", name="dev", service="author", grep="error")["structuredContent"]
        self.assertEqual(logs["lines"], "ERROR boom")

    def test_create_runs_as_a_job(self):
        r = self.call("create_environment", name="qa", aem="lts", memory="2g", forms=False)
        self.assertFalse(r["isError"], r)
        jid = r["structuredContent"]["job_id"]
        busy = self.call("start_environment", name="dev")  # other env: allowed (fails in the stub)
        self.assertFalse(busy["isError"])
        j = self.wait_job(jid)
        self.assertEqual(j["status"], "done")
        self.assertIn("ready", j["output_tail"])
        self.assertEqual(j["command"], "./aemctl create qa --aem lts --memory 2g --no-forms")
        failed = self.wait_job(busy["structuredContent"]["job_id"])
        self.assertEqual((failed["status"], failed["exit_code"]), ("failed", 3))
        self.assertIn("fail on purpose", failed["output_tail"])
        self.assertEqual(len(self.call("list_jobs")["structuredContent"]["jobs"]), 2)

    def test_argument_checks(self):
        bad = [("create_environment", {"name": "Bad Name"}), ("create_environment", {"name": "dev"}),
               ("create_environment", {"name": "x", "aem": "7"}), ("create_environment", {"name": "x", "memory": "lots"}),
               ("create_environment", {"name": "x", "evil": 1}), ("environment_logs", {"name": "dev", "service": "db"}),
               ("deploy_dispatcher", {"name": "dev", "repo": "--upload-pack=x"}),
               ("deploy_dispatcher", {"name": "dev", "path": "../../etc"}),
               ("flush_dispatcher_cache", {"name": "dev", "path": "content/site"}),
               ("flush_dispatcher_cache", {"name": "dev", "path": "/content/../etc"}),
               ("flush_dispatcher_cache", {"name": "dev", "path": "/x;rm -rf /"}),
               ("install_package", {"name": "dev", "package": "/etc/passwd"}),
               ("get_job", {"job_id": "../../x"})]
        for tool, args in bad:
            self.assertTrue(self.call(tool, **args)["isError"], (tool, args))
        with open(os.path.join(self.root, "calls.log")) as f:
            self.assertNotIn("create", f.read())

    def test_flush_dispatcher_cache(self):
        r = self.call("flush_dispatcher_cache", name="dev")
        self.assertFalse(r["isError"], r)
        r = self.call("flush_dispatcher_cache", name="dev", path="/content/site/en")
        self.assertFalse(r["isError"], r)
        with open(os.path.join(self.root, "calls.log")) as f:
            calls = f.read()
        self.assertIn("dispatcher flush dev\n", calls)
        self.assertIn("dispatcher flush dev --path /content/site/en", calls)

    def test_destroy_needs_confirmation(self):
        r = self.call("destroy_environment", name="dev", confirm_name="")
        self.assertTrue(r["isError"])
        self.assertIn("confirm", r["content"][0]["text"])
        r = self.call("destroy_environment", name="dev", confirm_name="dev")
        self.assertEqual(self.wait_job(r["structuredContent"]["job_id"])["status"], "done")

    def test_protocol_errors(self):
        self.assertEqual(self.rpc("nope")["error"]["code"], -32601)
        self.assertEqual(self.rpc("tools/call", {"name": "nope"})["error"]["code"], -32602)
        self.assertEqual(self.rpc("ping")["result"], {})


if __name__ == "__main__":
    unittest.main()
