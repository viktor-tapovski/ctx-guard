"""
Oh My Pi (omp) support: omp exposes its native tools under an MCP prefix
(mcp__custom-tools__bash/read/grep). ctx-guard maps those to the Claude tool
names its hooks match on, so bash rewriting and Read/Grep bounding fire under
omp exactly as under Claude Code.
"""
import json
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from test_antigravity import HookTestCase  # noqa: E402

import ctx_guard_common  # noqa: E402


class NormalizeTest(unittest.TestCase):
    def test_mcp_names_map_to_claude_names(self):
        cases = {
            "mcp__custom-tools__bash": "Bash",
            "mcp__custom-tools__read": "Read",
            "mcp__custom-tools__grep": "Grep",
        }
        for mcp, claude in cases.items():
            with self.subTest(tool=mcp):
                name, _ = ctx_guard_common.normalize_tool_call(
                    {"tool_name": mcp, "tool_input": {}})
                self.assertEqual(name, claude)

    def test_unknown_mcp_tool_passes_through(self):
        name, _ = ctx_guard_common.normalize_tool_call(
            {"tool_name": "mcp__custom-tools__wait", "tool_input": {}})
        self.assertEqual(name, "mcp__custom-tools__wait")


class OmpRewriteParityTest(HookTestCase):
    def test_bash_rewrite_fires_under_mcp_name(self):
        command = "git log"
        claude = json.loads(self.run_hook(self.claude_payload(command), "claude-code"))
        omp = json.loads(self.run_hook(
            {"session_id": "s1", "tool_name": "mcp__custom-tools__bash",
             "tool_input": {"command": command}}, "claude-code"))
        self.assertEqual(omp, claude)
        # Sanity: this command really is rewritten, so parity is meaningful.
        self.assertIn("updatedInput", claude.get("hookSpecificOutput", {}))


if __name__ == "__main__":
    unittest.main()
