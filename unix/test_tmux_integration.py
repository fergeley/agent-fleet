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
        tmux has dropped the pane that ended, and with it its window or its session. It covers every step that opens a pane.
        """
        real_run = subprocess.run

        def run(cmd: list, *args: object, **kwargs: object) -> subprocess.CompletedProcess:
            result = real_run(cmd, *args, **kwargs)
            if cmd[:1] == ["tmux"] and cmd[1] in ("new-session", "new-window", "split-window") and str(self.quitter) in cmd:
                deadline = time.time() + 10
                while True:
                    # With no tmux server left, list-panes fails, and that also means that the pane has ended.
                    panes = real_run(["tmux", "list-panes", "-a", "-F", "#{pane_start_command}"], capture_output=True, text=True)
                    if panes.returncode != 0 or str(self.quitter) not in panes.stdout:
                        break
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

    def pane_commands(self, name: str) -> list:
        return self.tmux("list-panes", "-s", "-t", "=" + name + ":", "-F", "#{pane_start_command}").stdout.splitlines()

    def test_a_client_in_a_later_tab_that_exits_at_once_is_reported_and_the_launch_goes_on(self) -> None:
        # job-2 opens the second tab and exits at once, so the window of that tab is gone when job-3 should split it.
        manifest = self.manifest("SingleWindow", "Claude", "Codex", "Claude", "Claude")
        for job, tab in zip(manifest["Jobs"][1:], ("second", "second", "third")):
            job["Tab"] = tab
        session = self.name("single")
        with self.exit_at_once():
            code, out = self.launch(manifest)
        self.assertEqual(code, 1)
        self.assertIn(f"job-3 did not stay open in tmux session {session}", out)
        self.assertNotIn(f"tmux session {session} ended", out)  # the session itself still runs
        self.assertTrue(self.session_exists(session))
        # job-1 and job-4 run, in the first and the third tab. The record is what Fleet opened: it did not open job-3.
        self.assertEqual(self.pane_count(session), 2)
        self.assertEqual(af.tmux_session_jobs(session), ["job-1", "job-2", "job-4"])
        self.assertEqual(self.states(manifest), ["observed", "observed", "absent", "observed"])

    def test_a_client_in_a_later_pane_that_exits_at_once_is_reported_and_the_launch_goes_on(self) -> None:
        # job-2 splits the first pane and exits at once, so the pane that job-4 should split is gone. job-3 still opens.
        manifest = self.manifest("SingleWindow", "Claude", "Codex", "Claude", "Claude")
        session = self.name("single")
        with self.exit_at_once():
            code, out = self.launch(manifest)
        self.assertEqual(code, 1)
        self.assertIn(f"job-4 did not stay open in tmux session {session}", out)
        self.assertEqual(self.pane_count(session), 2)
        self.assertEqual(af.tmux_session_jobs(session), ["job-1", "job-2", "job-3"])
        self.assertEqual(self.states(manifest), ["observed", "observed", "observed", "absent"])

    def test_a_step_that_fails_while_its_target_exists_still_raises(self) -> None:
        # The window and the session are there, and tmux refuses the step for another reason: that is a real failure.
        manifest = self.manifest("SingleWindow", "Claude", "Claude")
        plan = af.build_launch_plan(manifest, self.install)["Sessions"][0]
        commands = plan["TmuxCommands"]
        commands[1][1:1] = ["-l", "bogus"]  # a size that tmux cannot read
        with self.assertRaises(subprocess.CalledProcessError):
            af.run_session_plan(plan["SessionName"], commands, plan["StepJobs"])

    # Values that end with a semicolon: tmux reads one as the end of its command.

    def sentinel(self) -> None:
        """A session that any tmux command run on this server would show: a kill-server would end it."""
        self.assertEqual(self.tmux("new-session", "-d", "-s", "sentinel", str(self.sleeper)).returncode, 0)

    def test_a_job_value_that_ends_with_a_semicolon_is_refused_and_no_tmux_command_runs(self) -> None:
        self.sentinel()
        semicolon_dir = self.root / "semi;"
        self.git("-C", str(self.repo), "worktree", "add", "-q", "-b", "semi", str(semicolon_dir))
        semicolon_client = self.stub("client;", "exec sleep 300")
        cases = {
            "Args entry": (lambda m: m["Jobs"][0].update(Args=["--a", "x;"]), "A Jobs Args entry for job-1 cannot end with a semicolon"),
            "lone semicolon": (lambda m: m["Jobs"][0].update(Args=["--a", ";", "kill-server"]), "A Jobs Args entry for job-1 cannot end with a semicolon"),
            "Env value": (lambda m: m["Jobs"][0].update(Env={"K": "x;"}), "The Jobs Env value of K for job-1 cannot end with a semicolon"),
            "Directory": (lambda m: m["Jobs"][0].update(Directory=str(semicolon_dir)), f"The Jobs directory for job-1 cannot contain a semicolon: {semicolon_dir}"),
            "client path": (lambda m: m.update(Claude=str(semicolon_client)), "The Claude path cannot end with a semicolon"),
        }
        for name, (change, message) in cases.items():
            with self.subTest(name):
                manifest = self.manifest("SingleWindow", "Claude")
                change(manifest)
                with self.assertRaisesRegex(ValueError, message):
                    af.launch_tmux(manifest, self.install)
                self.assertEqual(self.session_names(), ["sentinel"])

    def test_main_refuses_an_argument_that_ends_with_a_semicolon_in_one_line(self) -> None:
        self.sentinel()
        manifest = self.manifest("SingleWindow", "Claude")
        manifest["Jobs"][0]["Args"] = ["--a", ";", "kill-server"]
        path = self.root / "manifest.json"
        path.write_text(json.dumps(manifest), encoding="utf-8")
        for extra in ((), ("--job", "job-1"), ("--print-plan",)):
            out, err = io.StringIO(), io.StringIO()
            # A terminal would show the selector prompt.
            with mock.patch.object(af, "is_interactive_session", return_value=False), contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                code = af.main(["--manifest", str(path), "--install-root", str(self.install), *extra])
            self.assertEqual((code, out.getvalue()), (1, ""), extra)
            self.assertEqual(err.getvalue(), "A Jobs Args entry for job-1 cannot end with a semicolon, because tmux reads it as a command separator.\n", extra)
        self.assertEqual(self.session_names(), ["sentinel"])

    def test_open_tab_refuses_a_value_that_would_reach_tmux_with_a_semicolon(self) -> None:
        self.sentinel()
        manifest = self.manifest("SingleWindow", "Claude")
        manifest_path = self.root / "manifest.json"
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        semicolon_dir = self.root / "tab;"
        self.git("-C", str(self.repo), "worktree", "add", "-q", "-b", "tabsemi", str(semicolon_dir))
        directory = str(self.worktrees[4])
        cases = {
            "tab title": (dict(directory=directory, tab_title="x;"), "The --tab-title cannot contain a semicolon."),
            "lone tab title": (dict(directory=directory, tab_title=";"), "The --tab-title cannot contain a semicolon."),
            "client argument": (dict(directory=directory, client_args=["--a", ";"]), "Client arguments passed to --open-tab cannot contain a semicolon."),
            "directory": (dict(directory=str(semicolon_dir)), f"The --open-tab directory cannot contain a semicolon: {semicolon_dir}"),
            "branch in the title": (dict(directory=directory, branch="feat;"), "A tmux argument cannot contain a semicolon, because tmux reads it as a command separator."),
        }
        for name, (options, message) in cases.items():
            for plan_only in (False, True):
                with self.subTest(name, plan_only=plan_only):
                    with self.assertRaisesRegex(ValueError, message):
                        af.open_tab(manifest, self.install, "Claude", manifest_path=manifest_path, plan_only=plan_only, **options)
                    self.assertEqual(self.session_names(), ["sentinel"])
        # a refused tab leaves no worktree or branch behind
        with self.assertRaises(ValueError):
            af.open_tab(manifest, self.install, "Claude", repository=str(self.repo), branch="new;", manifest_path=manifest_path)
        self.assertEqual(self.git_output("-C", str(self.repo), "branch", "--list", "new;"), "")

    def git_output(self, *args: str) -> str:
        return subprocess.run(["git", *args], check=True, capture_output=True, text=True).stdout.strip()

    def test_a_notice_that_ends_with_a_semicolon_reaches_tmux_unchanged(self) -> None:
        self.sentinel()
        for text in ("note;", "note\\;", "#1;", ";", "a;b"):
            with self.subTest(text):
                shown = self.tmux("display-message", "-p", af.tmux_text(text))
                self.assertEqual(shown.stdout, text + "\n")
                self.assertEqual(shown.stderr, "")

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
