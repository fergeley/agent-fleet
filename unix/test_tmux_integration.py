#!/usr/bin/env python3
"""Tests of the macOS/Linux launcher against a real tmux server.

test_agent_fleet.py mocks subprocess.run, so it cannot see how tmux reads a target. These tests run the launcher
functions unchanged against a private tmux server (its own TMUX_TMPDIR, killed in cleanUp), with real git worktrees
and stub clients. Only the attach step is replaced, because it needs a terminal.
"""

from __future__ import annotations

import contextlib
import io
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import agent_fleet as af


@unittest.skipIf(os.name == "nt", "tmux does not run on Windows")
@unittest.skipUnless(shutil.which("tmux"), "tmux is not on PATH")
class RealTmuxTests(unittest.TestCase):
    def setUp(self) -> None:
        # /tmp keeps the socket path short enough on macOS.
        self.root = Path(tempfile.mkdtemp(prefix="af-it-", dir="/tmp" if os.path.isdir("/tmp") else None))
        self.addCleanup(shutil.rmtree, str(self.root), ignore_errors=True)
        env = mock.patch.dict(os.environ, {"TMUX_TMPDIR": str(self.root / "tmux")})
        env.start()
        self.addCleanup(env.stop)
        os.environ.pop("TMUX", None)  # a test run inside tmux must not reach that server
        (self.root / "tmux").mkdir()
        self.addCleanup(lambda: subprocess.run(["tmux", "kill-server"], capture_output=True))
        # Nothing here has a terminal to attach to.
        attach = mock.patch.object(af, "tmux_attach")
        self.attach = attach.start()
        self.addCleanup(attach.stop)

        self.install = self.root / "install"
        self.install.mkdir()
        # --status asks the Claude client for its sessions with --json, which a pane never does.
        self.sleeper = self.stub("sleeper", 'test "$2" = --json && exit 1\nexec sleep 300')
        self.quitter = self.stub("quitter", "exit 0")
        self.repo = self.root / "repo"
        self.git("init", "-q", str(self.repo))
        self.git("-C", str(self.repo), "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", "init")
        self.worktrees = []
        for index in range(1, 6):
            path = self.root / f"wt{index}"
            self.git("-C", str(self.repo), "worktree", "add", "-q", "-b", f"branch-{index}", str(path))
            self.worktrees.append(path)

    def stub(self, name: str, body: str) -> Path:
        path = self.root / name
        path.write_text(f"#!/bin/sh\n{body}\n", encoding="utf-8")
        path.chmod(path.stat().st_mode | stat.S_IXUSR)
        return path

    def git(self, *args: str) -> None:
        subprocess.run(["git", *args], check=True, capture_output=True)

    def manifest(self, layout: str, *clients: str) -> dict:
        """Jobs job-1.. with the given clients: Claude stays open, Codex exits at once."""
        return {
            "DefaultMode": "Jobs",
            "JobsLayout": layout,
            "Claude": str(self.sleeper),
            "Codex": str(self.quitter),
            "Jobs": [{"Id": f"job-{i + 1}", "Client": client, "Directory": str(self.worktrees[i])} for i, client in enumerate(clients)],
        }

    def tmux(self, *args: str) -> subprocess.CompletedProcess:
        return subprocess.run(["tmux", *args], capture_output=True, text=True)

    def session_exists(self, name: str) -> bool:
        return self.tmux("has-session", "-t", "=" + name).returncode == 0

    def pane_count(self, name: str) -> int:
        proc = self.tmux("list-panes", "-s", "-t", "=" + name + ":", "-F", "#{pane_id}")
        return len(proc.stdout.split()) if proc.returncode == 0 else 0

    def session_names(self) -> list:
        return sorted(self.tmux("list-sessions", "-F", "#{session_name}").stdout.split())

    def name(self, suffix: str) -> str:
        return af.tmux_session_name(self.install, suffix)

    def exit_at_once(self) -> mock._patch:
        """Make a client that exits at once do so before Fleet's next tmux call.

        Without this the client usually exits a moment after that call, and Fleet does not see it (README says so).
        This forces the other order, the one that used to crash. The tmux call is the real one; this waits only until
        tmux has dropped the session of a pane that ended.
        """
        real_run = subprocess.run

        def run(cmd: list, *args: object, **kwargs: object) -> subprocess.CompletedProcess:
            result = real_run(cmd, *args, **kwargs)
            if cmd[:2] == ["tmux", "new-session"] and str(self.quitter) in cmd:
                deadline = time.time() + 10
                while real_run(["tmux", "has-session", "-t", "=" + cmd[cmd.index("-s") + 1]], capture_output=True).returncode == 0:
                    self.assertLess(time.time(), deadline, "the pane did not end")
                    time.sleep(0.02)
            return result

        return mock.patch.object(af.subprocess, "run", side_effect=run)

    def launch(self, manifest: dict, job_ids: list | None = None) -> tuple:
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = af.launch_tmux(manifest, self.install, job_ids=job_ids)
        self.attach.assert_not_called()
        return code, out.getvalue()

    def states(self, manifest: dict) -> list:
        return [row["Session"]["State"] for row in af.status_snapshot(manifest, self.install)["Jobs"]]

    # SingleWindow

    def test_a_single_window_launch_records_its_jobs_and_a_second_launch_reads_them(self) -> None:
        manifest = self.manifest("SingleWindow", "Claude", "Claude", "Claude")
        session = self.name("single")
        self.assertEqual(self.states(manifest), ["absent"] * 3)
        code, out = self.launch(manifest)
        self.assertEqual((code, out), (0, f"tmux session ready: {session} (attach with: tmux attach -t {session})\n"))
        self.assertEqual(self.pane_count(session), 3)
        self.assertEqual(af.tmux_session_jobs(session), ["job-1", "job-2", "job-3"])
        self.assertEqual(self.states(manifest), ["observed"] * 3)
        code, out = self.launch(manifest)
        self.assertEqual(code, 0)
        self.assertNotIn("already running", out)
        self.assertNotIn("older Fleet", out)
        self.assertEqual(self.pane_count(session), 3)

    def test_a_running_session_without_a_selected_job_is_named(self) -> None:
        manifest = self.manifest("SingleWindow", "Claude", "Claude", "Claude")
        session = self.name("single")
        self.assertEqual(self.launch(manifest, ["job-1", "job-2"])[0], 0)
        self.assertEqual(af.tmux_session_jobs(session), ["job-1", "job-2"])
        self.assertEqual(self.states(manifest), ["observed", "observed", "absent"])
        code, out = self.launch(manifest, ["job-1", "job-2", "job-3"])
        self.assertEqual(code, 1)
        self.assertIn(f"tmux session {session} is already running without job-3.", out)
        self.assertNotIn("older Fleet", out)

    def test_a_session_from_an_older_fleet_has_no_record(self) -> None:
        manifest = self.manifest("SingleWindow", "Claude", "Claude")
        session = self.name("single")
        self.assertEqual(self.tmux("new-session", "-d", "-s", session, str(self.sleeper)).returncode, 0)
        self.assertIsNone(af.tmux_session_jobs(session))
        self.assertEqual(self.states(manifest), ["observed"] * 2)
        code, out = self.launch(manifest)
        self.assertEqual(code, 1)
        self.assertIn(f"tmux session {session} was started by an older Fleet", out)

    def test_a_session_whose_name_starts_with_the_name_of_another_is_never_mixed_up(self) -> None:
        manifest = self.manifest("SingleWindow", "Claude", "Claude")
        session = self.name("single")
        sibling = session + "2"
        self.assertEqual(self.tmux("new-session", "-d", "-s", sibling, "-n", "other", str(self.sleeper)).returncode, 0)
        self.assertEqual(self.tmux("set-option", "-t", "=" + sibling + ":", "@agent_fleet_jobs", "x").returncode, 0)
        self.assertEqual(self.states(manifest), ["absent"] * 2)
        self.assertEqual(self.launch(manifest)[0], 0)
        self.assertEqual(self.pane_count(session), 2)
        self.assertEqual(self.pane_count(sibling), 1)
        self.assertEqual(af.tmux_session_jobs(session), ["job-1", "job-2"])
        self.assertEqual(af.tmux_session_jobs(sibling), ["x"])
        self.assertEqual(self.states(manifest), ["observed"] * 2)
        self.assertEqual(self.tmux("kill-session", "-t", "=" + session).returncode, 0)
        self.assertEqual(self.states(manifest), ["absent"] * 2)
        self.assertTrue(self.session_exists(sibling))

    def test_a_first_job_that_exits_at_once_opens_no_pane_in_a_session_with_a_longer_name(self) -> None:
        manifest = self.manifest("SingleWindow", "Codex", "Claude")
        manifest["Jobs"][1]["Tab"] = "second"
        session = self.name("single")
        sibling = session + "2"
        self.assertEqual(self.tmux("new-session", "-d", "-s", sibling, "-n", "other", str(self.sleeper)).returncode, 0)
        with self.exit_at_once():
            code, out = self.launch(manifest)
        self.assertEqual(code, 1)
        self.assertIn("did not stay open", out)
        self.assertIn("job-1, job-2", out)
        self.assertFalse(self.session_exists(session))
        self.assertEqual(self.pane_count(sibling), 1)
        self.assertEqual(self.tmux("list-windows", "-t", "=" + sibling + ":", "-F", "#{window_name}").stdout.split(), ["other"])

    def test_a_single_window_whose_only_job_exits_at_once_does_not_crash(self) -> None:
        manifest = self.manifest("SingleWindow", "Codex")
        with self.exit_at_once():
            code, out = self.launch(manifest)
        self.assertEqual(code, 1)
        self.assertIn(f"tmux session {self.name('single')} ended", out)
        self.assertIn("job-1 did not stay open", out)
        self.assertEqual(self.session_names(), [])

    # JobWindows

    def test_a_job_windows_launch_records_one_job_per_session_and_a_second_launch_reads_them(self) -> None:
        manifest = self.manifest("JobWindows", "Claude", "Claude", "Claude")
        names = [self.name(f"job-{i}") for i in (1, 2, 3)]
        code, out = self.launch(manifest)
        self.assertEqual((code, out), (0, f"tmux sessions ready: {', '.join(names)}\n"))
        for index, session in enumerate(names, 1):
            self.assertEqual(af.tmux_session_jobs(session), [f"job-{index}"])
        self.assertEqual(self.states(manifest), ["observed"] * 3)
        code, out = self.launch(manifest)
        self.assertEqual(code, 0)
        self.assertNotIn("already running", out)
        self.assertEqual(self.session_names(), sorted(names))

    def test_a_job_windows_client_that_exits_at_once_does_not_stop_the_later_sessions(self) -> None:
        manifest = self.manifest("JobWindows", "Codex", "Claude", "Claude")
        names = [self.name(f"job-{i}") for i in (1, 2, 3)]
        with self.exit_at_once():
            code, out = self.launch(manifest)
        self.assertEqual(code, 1)
        self.assertIn(f"tmux session {names[0]} ended", out)
        self.assertIn("job-1 did not stay open", out)
        self.assertEqual(self.session_names(), sorted(names[1:]))
        self.assertEqual([af.tmux_session_jobs(n) for n in names[1:]], [["job-2"], ["job-3"]])
        self.assertEqual(self.states(manifest), ["absent", "observed", "observed"])

    # --open-tab

    def open_tab(self, manifest: dict, **options: object) -> dict:
        manifest_path = self.root / "manifest.json"
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        return af.open_tab(manifest, self.install, "Claude", directory=str(self.worktrees[4]), manifest_path=manifest_path, **options)

    def test_a_session_that_open_tab_created_holds_no_job(self) -> None:
        manifest = self.manifest("SingleWindow", "Claude", "Claude")
        session = self.name("single")
        result = self.open_tab(manifest)
        self.assertEqual((result["Result"], result["WindowTarget"]), ("opened", "new"))
        self.assertEqual(af.tmux_session_jobs(session), [])
        self.assertEqual(self.states(manifest), ["absent"] * 2)
        code, out = self.launch(manifest)
        self.assertEqual(code, 1)
        self.assertIn(f"tmux session {session} is already running without job-1, job-2.", out)
        self.assertNotIn("older Fleet", out)

    def test_open_tab_adds_a_window_to_its_own_session_only(self) -> None:
        manifest = self.manifest("SingleWindow", "Claude", "Claude")
        session = self.name("single")
        self.assertEqual(self.tmux("new-session", "-d", "-s", session, str(self.sleeper)).returncode, 0)
        # A window that another session names after this one is not this session.
        self.assertEqual(self.tmux("new-session", "-d", "-s", "user", "-n", session + "-notes", str(self.sleeper)).returncode, 0)
        result = self.open_tab(manifest, tab_title="Claude:feat")
        self.assertEqual(result["WindowTarget"], "existing")
        windows = self.tmux("list-windows", "-t", "=" + session + ":", "-F", "#{window_name}").stdout.split()
        self.assertEqual(windows[-1], "Claude:feat")
        self.assertEqual(len(windows), 2)
        self.assertEqual(self.pane_count("user"), 1)


if __name__ == "__main__":
    unittest.main()
