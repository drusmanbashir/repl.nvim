#!/usr/bin/env python3
"""Launcher contracts using stub Kitty and real IPython history databases."""

from contextlib import closing
import json
import os
import shlex
import shutil
import socket
import sqlite3
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
LAUNCH = ROOT / "bin/repl-launch"
RESTART = ROOT / "bin/slime-repl-restart"


class RuntimeContract(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="repl-runtime-contract-")
        self.addCleanup(self.temp.cleanup)
        self.work = Path(self.temp.name)
        self.log = self.work / "calls.jsonl"
        self.socket_path = self.work / "kitty.sock"
        listener = socket.socket(socket.AF_UNIX)
        self.addCleanup(listener.close)
        listener.bind(str(self.socket_path))
        self.kitty = self.work / "kitty"
        self.kitty.write_text(
            "#!/usr/bin/env python3\n"
            "import json, os, socket, sys\n"
            "from pathlib import Path\n"
            "args = sys.argv[1:]\n"
            "with open(os.environ['REPL_TEST_LOG'], 'a') as f: f.write(json.dumps(args) + '\\n')\n"
            "marker = Path(os.environ['REPL_TEST_LOG'] + '.cold')\n"
            "if '--listen-on' in args:\n"
            "    path = args[args.index('--listen-on') + 1].removeprefix('unix:')\n"
            "    with socket.socket(socket.AF_UNIX) as k: k.bind(path)\n"
            "    marker.touch()\n"
            "elif 'ls' in args:\n"
            "    title = os.environ['DL_REPL_WINDOW_TITLE']\n"
            "    children = [{'id': 29, 'title': title}]\n"
            "    if marker.exists() or os.environ.get('REPL_TEST_EXISTING'):\n"
            "        print(json.dumps([{'wm_name': title, 'tabs': [{'windows': children}]}]))\n"
            "    else:\n"
            "        print('[]')\n"
            "elif 'launch' in args:\n"
            "    print('29')\n"
        )
        self.kitty.chmod(0o755)

    def environment(self, **updates):
        env = os.environ.copy()
        env.update({
            "REPL_TEST_LOG": str(self.log),
            "NVIM_SLIME_KITTY_BIN": str(self.kitty),
            "DL_REPL_SOCKET": f"unix:{self.socket_path}",
            "DL_REPL_WINDOW_TITLE": "test-repl-1",
            "DL_REPL_NO_FOCUS": "0",
        })
        env.update(updates)
        return env

    def calls(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def test_generic_launcher_command_is_not_a_python_override(self):
        env = self.environment(DL_REPL_COMMAND=f"{RESTART} start-ipython")
        env.pop("NVIM_REPL_COMMAND", None)
        env.pop("NVIM_SLIME_IPYTHON_START_COMMAND", None)
        probe = (
            "import importlib.machinery, json; "
            f"m=importlib.machinery.SourceFileLoader('restart', {str(RESTART)!r}).load_module(); "
            "print(json.dumps(m.configured_repl_command()))"
        )
        result = subprocess.run(["python3", "-c", probe], env=env, check=True, capture_output=True, text=True)
        self.assertIsNone(json.loads(result.stdout))

    def test_custom_command_uses_pinned_interpreter_before_parent_path(self):
        home = self.work / "home"
        pinned = self.work / "project-bin"
        parent = self.work / "parent-bin"
        home.mkdir()
        pinned.mkdir()
        parent.mkdir()
        (home / ".profile").write_text(f"export PATH={parent}:/usr/bin:/bin\n")
        for directory, source in ((pinned, "pinned"), (parent, "parent")):
            executable = directory / "ipython"
            executable.write_text(
                "#!/usr/bin/env python3\n"
                "import json, os, socket, sys\n"
            "from pathlib import Path\n"
                f"source = {source!r}\n"
                "open(os.environ['IPYTHON_CAPTURE'], 'w').write(json.dumps({'source': source, 'argv': sys.argv[1:], 'path': os.environ['PATH'], 'pinned': os.environ['NVIM_SLIME_IPYTHON_EXECUTABLE']}))\n"
            )
            executable.chmod(0o755)
        capture = self.work / "selected-ipython.json"
        pinned_command = "project-bin/ipython"
        env = self.environment(
            HOME=str(home),
            PATH=f"{parent}:/usr/bin:/bin",
            NVIM_SLIME_IPYTHON_EXECUTABLE=pinned_command,
            NVIM_REPL_COMMAND='test "$0" = sh && cd home && ipython',
            IPYTHON_CAPTURE=str(capture),
        )
        subprocess.run([str(RESTART), "start-ipython"], env=env, cwd=self.work, check=True, timeout=5)
        result = json.loads(capture.read_text())
        self.assertEqual(result["source"], "pinned")
        self.assertTrue(result["path"].startswith(f"{pinned}:"))
        self.assertEqual(result["pinned"], pinned_command)
        self.assertIn("--no-autoindent", result["argv"])

    def test_restart_appends_ipython_flags_and_bundled_peek_server(self):
        capture = self.work / "ipython.json"
        fake_ipython = self.work / "ipython"
        fake_ipython.write_text(
            "#!/usr/bin/env python3\n"
            "import json, os, socket, sys\n"
            "from pathlib import Path\n"
            "open(os.environ['IPYTHON_CAPTURE'], 'w').write(json.dumps({'argv': sys.argv[1:], 'role': os.environ['DL_ROLE']}))\n"
        )
        fake_ipython.chmod(0o755)
        env = self.environment(NVIM_REPL_COMMAND=str(fake_ipython), IPYTHON_CAPTURE=str(capture))
        subprocess.run([str(RESTART), "start-ipython"], env=env, check=True)
        result = json.loads(capture.read_text())
        self.assertEqual(result["argv"][:2], ["--no-autoindent", "--TerminalInteractiveShell.term_title=False"])
        peek = result["argv"][result["argv"].index("-i") + 1]
        self.assertEqual(Path(peek), ROOT / "python/repl_peek_server.py")
        self.assertEqual(result["role"], "repl")

    def check_ipython_history(self, command="", *, configured=False, timeout_ms=5000):
        interpreters = os.environ.get("REPL_AUDIT_IPYTHON") or shutil.which("ipython")
        if not interpreters:
            self.skipTest("IPython is unavailable")
        config = self.work / "project settings.py"
        config.write_text("""c.InteractiveShellApp.exec_lines = ["cold_config_value = 'from project config'"]\n""")
        result = self.work / "history.json"
        payload = (
            "import json, os, time; from pathlib import Path; h = get_ipython().history_manager\n"
            "for attempt in range(100):\n"
            "    if hasattr(h.save_thread, 'db'): break\n"
            "    time.sleep(0.01)\n"
            "\n"
            "Path(os.environ['COLD_HISTORY_RESULT']).write_text(json.dumps([globals().get('cold_config_value'), "
            "[(db.execute('PRAGMA journal_mode').fetchone()[0], db.execute('PRAGMA synchronous').fetchone()[0], "
            "db.execute('PRAGMA busy_timeout').fetchone()[0]) for db in (h.db, h.save_thread.db)]])); exit()\n"
        )
        for index, executable in enumerate(interpreters.split(os.pathsep)):
            with self.subTest(executable=executable, command=command):
                profile = self.work / f"profile-{index}"
                env = self.environment(
                    IPYTHONDIR=str(profile),
                    NVIM_SLIME_IPYTHON_EXECUTABLE=executable,
                    NVIM_REPL_COMMAND=command.format(ipython=shlex.quote(executable), config=shlex.quote(str(config))),
                    COLD_HISTORY_RESULT=str(result),
                )
                proc = subprocess.run([str(RESTART), "start-ipython"], env=env, cwd=self.work,
                                      input=payload, text=True, capture_output=True, timeout=10)
                self.assertEqual(proc.returncode, 0, proc.stderr)
                self.assertTrue(result.is_file(), proc.stdout + proc.stderr)
                value, connections = json.loads(result.read_text())
                result.unlink()
                self.assertEqual(value, "from project config" if configured else None)
                self.assertEqual(connections, [["wal", 2, timeout_ms], ["wal", 2, timeout_ms]])
                database = profile / "profile_default/history.sqlite"
                with closing(sqlite3.connect(f"{database.as_uri()}?mode=ro", uri=True)) as db:
                    self.assertEqual(db.execute("PRAGMA integrity_check").fetchone()[0], "ok")
                    self.assertGreater(db.execute("SELECT count(*) FROM history").fetchone()[0], 0)

    def test_new_history_uses_wal_and_full_in_both_connections(self):
        self.check_ipython_history()

    def test_direct_ipython_keeps_user_config(self):
        self.check_ipython_history("ipython --config={config}", configured=True)

    def test_ipython_module_keeps_user_config(self):
        self.check_ipython_history("python -m IPython --config={config}", configured=True)

    def test_shell_variable_ipython_keeps_user_config(self):
        self.check_ipython_history('IP={ipython}; "$IP" --config={config}', configured=True)

    def test_ipython_cli_history_options_preserve_timeout(self):
        self.check_ipython_history(
            """ipython '--HistoryManager.connection_options={{"check_same_thread":False,"timeout":0.3}}'""",
            timeout_ms=300,
        )

    def test_cold_placement_failure_is_reported_once_and_keeps_window(self):
        self.socket_path.unlink()
        placement = self.work / "place"
        placement.write_text("#!/bin/sh\nprintf '%s\\n' 'malformed geometry' 'invalid rectangle' >&2\nexit 1\n")
        placement.chmod(0o755)
        env = self.environment(DL_REPL_PLACE_WINDOW=str(placement))
        proc = subprocess.run([str(LAUNCH)], env=env, check=True, capture_output=True, text=True, timeout=10)
        self.assertIn("--listen-on", self.calls()[0])
        self.assertEqual(proc.stdout.strip(), "29")
        self.assertEqual(len(proc.stderr.splitlines()), 1, proc.stderr)
        self.assertIn("malformed geometry", proc.stderr)

    def test_r_warm_launch_uses_r_command_and_forwards_environment(self):
        env = self.environment(
            DL_REPL_FAMILY="r",
            DL_REPL_COMMAND="R --quiet --no-save",
            NVIM_REPL_COMMAND="stale python command",
            NVIM_REPL_ENVS_CONFIG="/tmp/repl-env-map.json",
            PYTHONPATH="/tmp/repl-project",
        )
        subprocess.run([str(LAUNCH)], env=env, check=True)
        launch = self.calls()[-1]
        self.assertEqual(launch[launch.index("-lc") + 1], "export KITTY_SHELL_INTEGRATION=no-title; exec R --quiet --no-save")
        joined = " ".join(launch)
        self.assertIn("DL_REPL_COMMAND=R --quiet --no-save", joined)
        self.assertIn("NVIM_REPL_COMMAND", joined)
        self.assertIn("NVIM_REPL_ENVS_CONFIG=/tmp/repl-env-map.json", joined)
        self.assertIn("PYTHONPATH=/tmp/repl-project", joined)
        self.assertNotIn("--no-autoindent", joined)
        self.assertNotIn("repl_peek_server.py", joined)

    def test_lua_cold_launch_does_not_route_through_python(self):
        self.socket_path.unlink()
        env = self.environment(DL_REPL_FAMILY="lua", DL_REPL_COMMAND="lua")
        proc = subprocess.run([str(LAUNCH)], env=env, check=True, capture_output=True, text=True)
        launch = self.calls()[0]
        self.assertEqual(proc.stdout.strip(), "29")
        self.assertIn("--listen-on", launch)
        self.assertEqual(launch[launch.index("-lc") + 1], "export KITTY_SHELL_INTEGRATION=no-title; exec lua")
        if os.uname().sysname == "Darwin":
            self.assertNotIn("--class", launch)
        else:
            self.assertIn("--class", launch)
        self.assertNotIn("start-ipython", " ".join(launch))
        self.assertNotIn("NVIM_REPL_COMMAND=", " ".join(launch))

    def test_existing_title_returns_exact_child_without_launch(self):
        env = self.environment(REPL_TEST_EXISTING="1")
        proc = subprocess.run([str(LAUNCH)], env=env, check=True, capture_output=True, text=True)
        self.assertEqual(proc.stdout.strip(), "29")
        self.assertTrue(all("launch" not in args for args in self.calls()))

    def test_python_warm_launch_forwards_only_explicit_custom_command(self):
        env = self.environment(
            DL_REPL_FAMILY="python",
            DL_REPL_COMMAND="/plugin/bin/slime-repl-restart start-ipython",
            NVIM_REPL_COMMAND="systemd-run --user --scope -p MemoryMax=1G ipython",
        )
        subprocess.run([str(LAUNCH)], env=env, check=True)
        launch = self.calls()[-1]
        joined = " ".join(launch)
        self.assertIn("NVIM_REPL_COMMAND=systemd-run --user --scope -p MemoryMax=1G ipython", joined)
        command = launch[launch.index("-lc") + 1]
        self.assertIn(f"{RESTART} start-ipython; exec ", command)
        self.assertTrue(command.endswith(' -l'))
        self.assertNotIn("DL_REPL_COMMAND=/plugin", joined)


if __name__ == "__main__":
    unittest.main()
