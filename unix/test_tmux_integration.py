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
    TMUX_CONF = ""

    def setUp(self) -> None:
        # /tmp keeps the socket path short enough on macOS.
        # tmux reports a pane folder by its real path, and /tmp is a link to /private/tmp on macOS.
        self.root = Path(os.path.realpath(tempfile.mkdtemp(prefix="af-it-", dir="/tmp" if os.path.isdir("/tmp") else None)))
        self.addCleanup(shutil.rmtree, str(self.root), ignore_errors=True)
        # The server reads this config. The classes below change it, so that every test runs with each index setting.
        (self.root / "home").mkdir()
        (self.root / "home" / ".tmux.conf").write_text(self.TMUX_CONF, encoding="utf-8")
        env = mock.patch.dict(os.environ, {"TMUX_TMPDIR": str(self.root / "tmux"), "HOME": str(self.root / "home")})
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

    def launch(self, manifest: dict, job_ids: list | None = None, job_id: str = "") -> tuple:
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = af.launch_tmux(manifest, self.install, job_id=job_id, job_ids=job_ids)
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

    def window_panes(self, name: str) -> list:
        """The number of panes of each window of a session, in the order of the windows."""
        rows = self.tmux("list-panes", "-s", "-t", "=" + name + ":", "-F", "#{window_index} #{pane_id}").stdout.splitlines()
        counts: dict = {}
        for row in rows:
            window = row.split()[0]
            counts[window] = counts.get(window, 0) + 1
        return [counts[window] for window in sorted(counts, key=int)]

    def pane_ids(self, name: str) -> dict:
        """The process of each pane of a session by pane ID: a pane that Fleet restarted would show another process."""
        rows = self.tmux("list-panes", "-s", "-t", "=" + name + ":", "-F", "#{pane_id} #{pane_pid}").stdout.splitlines()
        return dict(row.split() for row in rows)

    def test_a_running_session_without_a_selected_job_opens_it_in_a_new_window(self) -> None:
        # Pass 12: a session that lacked a selected job printed "is already running without ... Close it" and exited 1.
        manifest = self.manifest("SingleWindow", "Claude", "Claude", "Claude")
        session = self.name("single")
        self.assertEqual(self.launch(manifest, ["job-1", "job-2"])[0], 0)
        self.assertEqual(af.tmux_session_jobs(session), ["job-1", "job-2"])
        self.assertEqual(self.states(manifest), ["observed", "observed", "absent"])
        before = self.pane_ids(session)
        code, out = self.launch(manifest, ["job-1", "job-2", "job-3"])
        self.assertEqual((code, out), (0, f"tmux session ready: {session} (attach with: tmux attach -t {session})\n"))
        self.assertEqual(af.tmux_session_jobs(session), ["job-1", "job-2", "job-3"])
        self.assertEqual(self.states(manifest), ["observed"] * 3)
        self.assertEqual(self.window_panes(session), [2, 1])
        # the jobs that were open stay as they were: the same panes, with the same processes
        self.assertEqual({pane: pid for pane, pid in self.pane_ids(session).items() if pane in before}, before)
        # a second launch has nothing to add
        self.assertEqual(self.launch(manifest)[0], 0)
        self.assertEqual(self.window_panes(session), [2, 1])

    def test_a_job_alone_is_added_to_the_running_shared_session(self) -> None:
        # Pass 12: --job job-1 against a shared session that lacked job-1 said so and exited 1.
        manifest = self.manifest("SingleWindow", "Claude", "Claude", "Claude")
        session = self.name("single")
        self.assertEqual(self.launch(manifest, job_id="job-2")[0], 0)
        self.assertEqual(af.tmux_session_jobs(session), ["job-2"])
        before = self.pane_ids(session)
        # a plain launch of every job adds job-1 and job-3, and does not restart job-2
        code, out = self.launch(manifest)
        self.assertEqual((code, out), (0, f"tmux session ready: {session} (attach with: tmux attach -t {session})\n"))
        self.assertEqual(sorted(af.tmux_session_jobs(session)), ["job-1", "job-2", "job-3"])
        self.assertEqual(self.pane_jobs(session), {"fleet": ["job-1", "job-2", "job-3"]})
        self.assertEqual(self.window_panes(session), [1, 2])
        self.assertEqual({pane: pid for pane, pid in self.pane_ids(session).items() if pane in before}, before)
        self.assertEqual(self.states(manifest), ["observed"] * 3)
        # one job of the same session
        self.tmux("kill-server")
        self.assertEqual(self.launch(manifest, job_id="job-1")[0], 0)
        code, out = self.launch(manifest, job_id="job-3")
        self.assertEqual((code, out), (0, f"tmux session ready: {session} (attach with: tmux attach -t {session})\n"))
        self.assertEqual(sorted(af.tmux_session_jobs(session)), ["job-1", "job-3"])
        self.assertEqual(self.window_panes(session), [1, 1])

    def test_a_session_that_holds_a_job_that_the_manifest_no_longer_lists_gets_nothing_added(self) -> None:
        # Pass 15: the record holds job IDs only. A job that was renamed (same directory, new ID) counted as missing, so a second
        # agent opened next to the one that ran in that worktree. Fleet now adds nothing and says how to start again.
        session = self.name("single")
        line = (
            f"tmux session {session} holds jobs that the manifest no longer lists (job-1), so Fleet adds nothing to it. "
            f"Close it (tmux kill-session -t {session}) and run agent-fleet again to open the selected jobs.\n"
        )
        ready = f"tmux session ready: {session} (attach with: tmux attach -t {session})\n"
        renamed = self.manifest("SingleWindow", "Claude", "Claude")
        self.assertEqual(self.launch(renamed)[0], 0)
        before = self.pane_ids(session)
        renamed["Jobs"][0]["Id"] = "job-9"
        self.assertEqual(self.launch(renamed), (1, line + ready))
        self.assertEqual((self.pane_ids(session), af.tmux_session_jobs(session)), (before, ["job-1", "job-2"]))
        # a job that was removed, while the session lacks another job
        self.tmux("kill-server")
        manifest = self.manifest("SingleWindow", "Claude", "Claude", "Claude")
        self.assertEqual(self.launch(manifest, ["job-1", "job-2"])[0], 0)
        before = self.pane_ids(session)
        del manifest["Jobs"][0]
        self.assertEqual(self.launch(manifest), (1, line + ready))
        self.assertEqual((self.pane_ids(session), af.tmux_session_jobs(session)), (before, ["job-1", "job-2"]))
        # a removed job that leaves nothing to add is no problem, and a session of manifest jobs still gets the missing ones
        self.assertEqual(self.launch(manifest, ["job-2"]), (0, ready))
        self.tmux("kill-server")
        self.assertEqual(self.launch(manifest, ["job-2"])[0], 0)
        self.assertEqual(self.launch(manifest), (0, ready))
        self.assertEqual(af.tmux_session_jobs(session), ["job-2", "job-3"])

    def test_a_job_that_shares_a_directory_with_another_job_is_refused_before_tmux_runs(self) -> None:
        # Pass 14: --job job-2 was added to a session that held job-1, in the same directory, so two agents shared a worktree.
        manifest = self.manifest("SingleWindow", "Claude", "Claude", "Claude")
        session = self.name("single")
        self.assertEqual(self.launch(manifest, job_id="job-1")[0], 0)
        self.assertEqual(af.tmux_session_jobs(session), ["job-1"])
        # the manifest changes while the session runs, and job-2 now shares the directory of job-1
        manifest["Jobs"][1]["Directory"] = manifest["Jobs"][0]["Directory"]
        path = self.root / "manifest.json"
        path.write_text(json.dumps(manifest), encoding="utf-8")
        for extra in (("--job", "job-2"), ("--job", "job-1")):
            out, err = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                code = af.main(["--manifest", str(path), "--install-root", str(self.install), *extra])
            self.assertEqual((code, out.getvalue()), (1, ""), extra)
            self.assertEqual(err.getvalue(), f"Jobs job-1 and job-2 use the same worktree: {self.worktrees[0]}\n", extra)
            self.assertEqual((self.pane_count(session), af.tmux_session_jobs(session)), (1, ["job-1"]), extra)
        # as in a launch with a selection, two jobs that the launch skips share no directory either
        with self.assertRaisesRegex(ValueError, "use the same worktree"):
            self.launch(manifest, job_id="job-3")
        # and with no session running, the same manifest opens nothing
        self.tmux("kill-server")
        for job in ("job-1", "job-2"):
            with self.assertRaisesRegex(ValueError, "use the same worktree"):
                self.launch(manifest, job_id=job)
        self.assertEqual(self.session_names(), [])

    def test_the_missing_jobs_of_a_selection_open_in_one_new_window_for_each_tab(self) -> None:
        session = self.name("single")
        shapes = {
            "the missing jobs share a tab": [2, 2],
            "the missing jobs are in two tabs": [2, 1, 1],
            "the missing jobs are in two tabs, one of two": [2, 2, 1],
        }
        for label, shape in shapes.items():
            with self.subTest(label):
                self.tmux("kill-server")
                manifest = self.tab_manifest(shape)
                self.assertEqual(self.launch(manifest, ["job-1", "job-2"])[0], 0)
                before = self.pane_ids(session)
                code, out = self.launch(manifest)
                self.assertEqual((code, out), (0, f"tmux session ready: {session} (attach with: tmux attach -t {session})\n"))
                expected: dict = {}
                number = 0
                for tab, count in enumerate(shape):
                    expected["fleet" if tab == 0 else f"tab{tab}"] = [f"job-{number + i + 1}" for i in range(count)]
                    number += count
                self.assertEqual(self.pane_jobs(session), expected)
                self.assertEqual(self.window_panes(session), shape)
                self.assertEqual(sorted(af.tmux_session_jobs(session)), [f"job-{i + 1}" for i in range(sum(shape))])
                self.assertEqual({pane: pid for pane, pid in self.pane_ids(session).items() if pane in before}, before)

    def test_a_missing_job_that_exits_at_once_is_reported_and_the_others_open(self) -> None:
        # job-2 opens the new window and job-3 exits at once. job-5 should open from the pane of job-3, and job-4 opens from job-2.
        manifest = self.tab_manifest([1, 4])
        manifest["Jobs"][2]["Client"] = "Codex"
        session = self.name("single")
        self.assertEqual(self.launch(manifest, ["job-1"])[0], 0)
        with self.exit_at_once():
            code, out = self.launch(manifest)
        self.assertEqual(code, 1)
        printed = out.splitlines()
        self.assertEqual(printed[:-1], [f"job-5 did not open in tmux session {session}, because job-3 exited as soon as it started."])
        self.assertTrue(printed[-1].startswith("tmux session ready"), out)
        self.assertEqual(self.pane_jobs(session), {"fleet": ["job-1"], "tab1": ["job-2", "job-4"]})
        # the record holds the jobs that opened, so a later launch opens only job-5
        self.assertEqual(sorted(af.tmux_session_jobs(session)), ["job-1", "job-2", "job-3", "job-4"])
        # the record holds job-3, as it holds a job that exits a moment after it started: the documented limit
        self.assertEqual(self.states(manifest), ["observed"] * 4 + ["absent"])

    def test_a_session_that_ends_while_a_missing_job_opens_is_reported(self) -> None:
        manifest = self.manifest("SingleWindow", "Claude", "Claude")
        session = self.name("single")
        self.assertEqual(self.launch(manifest, ["job-1"])[0], 0)
        real_run = subprocess.run

        def run(cmd: list, *args: object, **kwargs: object) -> subprocess.CompletedProcess:
            result = real_run(cmd, *args, **kwargs)
            if cmd[:2] == ["tmux", "show-options"]:  # Fleet has read the record, and the session ends before its next step
                real_run(["tmux", "kill-server"], capture_output=True)
                while real_run(["tmux", "list-sessions"], capture_output=True).returncode == 0:
                    time.sleep(0.02)
            return result

        with mock.patch.object(af.subprocess, "run", side_effect=run):
            code, out = self.launch(manifest)
        self.assertEqual(code, 1)
        self.assertEqual(out, f"tmux session {session} ended before Fleet could add job-2 to it.\n")
        self.assertFalse(self.session_exists(session))

    def failing_step(self, kind: str, step: str, number: int) -> mock._patch:
        """Make the number-th run of the tmux command step fail: tmux refuses an option that does not exist, or Ctrl-C arrives."""
        real_run = subprocess.run
        seen = [0]

        def run(cmd: list, *args: object, **kwargs: object) -> subprocess.CompletedProcess:
            if cmd[:2] == ["tmux", step]:
                seen[0] += 1
                if seen[0] == number:
                    if kind == "interrupt":
                        raise KeyboardInterrupt()
                    cmd = ["tmux", step, "--no-such-option"]
            return real_run(cmd, *args, **kwargs)

        return mock.patch.object(af.subprocess, "run", side_effect=run)

    def test_a_launch_that_fails_part_way_records_the_panes_that_opened(self) -> None:
        # Pass 13: the panes that opened before the failure were not recorded. On a new session there was no record at all,
        # so a later launch said "started by an older Fleet" and opened nothing; on a running one it opened them twice.
        manifest = self.manifest("SingleWindow", "Claude", "Claude", "Claude")
        session = self.name("single")
        for kind, error in (("step", af.TmuxStepError), ("interrupt", KeyboardInterrupt)):
            for adding in (False, True):
                with self.subTest(kind=kind, adding=adding):
                    self.tmux("kill-server")
                    if adding:
                        self.assertEqual(self.launch(manifest, ["job-1"])[0], 0)
                    # a new session opens job-1 and job-2 and fails at job-3. A running one gets job-2 and fails at job-3.
                    with self.failing_step(kind, "split-window", 1 if adding else 2), self.assertRaises(error):
                        self.launch(manifest)
                    self.assertEqual(sorted(af.tmux_session_jobs(session)), ["job-1", "job-2"])
                    self.assertEqual(self.states(manifest), ["observed", "observed", "absent"])
                    panes = self.pane_count(session)
                    # the next launch opens job-3 only: it neither reopens the others nor calls the session an older one
                    code, out = self.launch(manifest)
                    self.assertEqual((code, out), (0, f"tmux session ready: {session} (attach with: tmux attach -t {session})\n"))
                    self.assertEqual(self.pane_count(session), panes + 1)
                    self.assertEqual(sorted(af.tmux_session_jobs(session)), ["job-1", "job-2", "job-3"])
                    self.assertEqual(self.states(manifest), ["observed"] * 3)

    def test_a_session_from_an_older_fleet_has_no_record(self) -> None:
        manifest = self.manifest("SingleWindow", "Claude", "Claude")
        session = self.name("single")
        self.assertEqual(self.tmux("new-session", "-d", "-s", session, str(self.sleeper)).returncode, 0)
        self.assertIsNone(af.tmux_session_jobs(session))
        self.assertEqual(self.states(manifest), ["observed"] * 2)
        code, out = self.launch(manifest)
        self.assertEqual(code, 1)
        self.assertIn(f"tmux session {session} was started by an older Fleet", out)
        # it keeps its panes: Fleet opens nothing in a session whose jobs it cannot tell
        self.assertEqual(self.window_panes(session), [1])
        self.assertIsNone(af.tmux_session_jobs(session))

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
        self.assertIn(f"job-3 did not open in tmux session {session}, because job-2 exited as soon as it started.", out)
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
        self.assertIn(f"job-4 did not open in tmux session {session}, because job-2 exited as soon as it started.", out)
        self.assertEqual(self.pane_count(session), 2)
        self.assertEqual(af.tmux_session_jobs(session), ["job-1", "job-2", "job-3"])
        self.assertEqual(self.states(manifest), ["observed", "observed", "observed", "absent"])

    def test_a_step_that_fails_while_its_target_exists_still_raises(self) -> None:
        # The window and the session are there, and tmux refuses the step for another reason: that is a real failure.
        manifest = self.manifest("SingleWindow", "Claude", "Claude")
        plan = af.build_launch_plan(manifest, self.install)["Sessions"][0]
        commands = plan["TmuxCommands"]
        # After the -t pair, so that tmux_target_index still finds the target and tmux_target_exists decides.
        at = commands[1].index("-c")
        commands[1][at:at] = ["-l", "bogus"]  # a size that tmux cannot read
        self.assertIsNotNone(af.tmux_target_index(commands[1]))
        with self.assertRaises(af.TmuxStepError) as raised:
            af.run_session_plan(plan["SessionName"], commands, plan["StepJobs"])
        # tmux's own size error, not "can't find pane", which a failed lookup would give
        self.assertIn("invalid", str(raised.exception))
        self.assertNotIn("can't find", str(raised.exception))

    def test_a_job_whose_args_hold_t_opens_normally(self) -> None:
        # P6-1: the Args are the client's. The step that opens the session has no target, so none of them is one.
        log = self.root / "args.log"
        recorder = self.stub("recorder", f'printf "%s|" "$@" >> {log}\necho >> {log}\nexec sleep 300')
        manifest = self.manifest("SingleWindow", "Claude", "Claude", "Claude")
        manifest["Claude"] = str(recorder)
        for job, args in zip(manifest["Jobs"], (["agents", "-t"], ["-t", "{pane:job-1}"], ["-t", "{window:job-1}", "-t"])):
            job["Args"] = args
        code, _ = self.launch(manifest)
        self.assertEqual(code, 0)
        self.assertEqual(self.pane_count(self.name("single")), 3)
        deadline = time.time() + 10
        while len(log.read_text().splitlines() if log.exists() else []) < 3 and time.time() < deadline:
            time.sleep(0.05)
        self.assertEqual(sorted(log.read_text().splitlines()), ["-t|{pane:job-1}|", "-t|{window:job-1}|-t|", "agents|-t|"])
        # a job of its own session, whose step has no target either
        self.tmux("kill-server")
        manifest["JobsLayout"] = "JobWindows"
        manifest["Jobs"] = manifest["Jobs"][:1]
        self.assertEqual(self.launch(manifest)[0], 0)
        self.assertEqual(self.pane_count(self.name("job-1")), 1)

    def test_an_id_that_another_server_hands_out_is_not_used(self) -> None:
        # D-2: the first client exits at once, the server ends, and a stranger's server starts before Fleet's next call. It
        # hands out the same IDs, so a target of %0 would split the stranger's pane. The session name in the target prevents it.
        plan = af.build_launch_plan(self.manifest("SingleWindow", "Claude", "Claude"), self.install)["Sessions"][0]
        real_run = subprocess.run
        printed: list = []

        def run(cmd: list, *args: object, **kwargs: object) -> subprocess.CompletedProcess:
            result = real_run(cmd, *args, **kwargs)
            if cmd[:2] == ["tmux", "new-session"] and not printed:
                printed.extend(result.stdout.split())
                real_run(["tmux", "kill-server"], capture_output=True)
                while real_run(["tmux", "list-sessions"], capture_output=True).returncode == 0:  # kill-server returns before the server is gone
                    time.sleep(0.02)
                real_run(["tmux", "new-session", "-d", "-s", "user", str(self.sleeper)], check=True, capture_output=True)
            return result

        with mock.patch.object(af.subprocess, "run", side_effect=run):
            self.assertIsNone(af.run_session_plan(plan["SessionName"], plan["TmuxCommands"], plan["StepJobs"]))
        # the test is only meaningful when the stranger's pane has the ID that Fleet was given
        self.assertEqual(self.tmux("list-panes", "-a", "-F", "#{window_id} #{pane_id}").stdout.split(), printed)
        self.assertEqual(self.session_names(), ["user"])
        self.assertEqual(self.pane_count("user"), 1)

    def test_a_first_step_that_tmux_refuses_shows_the_text_of_tmux(self) -> None:
        # D-4: the session is there already, and the person has to see why tmux refused.
        plan = af.build_launch_plan(self.manifest("SingleWindow", "Claude"), self.install)["Sessions"][0]
        self.assertEqual(self.tmux("new-session", "-d", "-s", plan["SessionName"], str(self.sleeper)).returncode, 0)
        with self.assertRaises(subprocess.CalledProcessError) as caught:
            af.run_session_plan(plan["SessionName"], plan["TmuxCommands"], plan["StepJobs"])
        self.assertIn("duplicate session", str(caught.exception))

    def pane_jobs(self, name: str) -> dict:
        """The jobs that run in each window of a session, found by the folder that each pane started in.

        A pane reports its folder only when its process has changed into it, so this waits until every pane has.
        """
        by_folder = {str(path): f"job-{index}" for index, path in enumerate(self.worktrees, 1)}
        deadline = time.time() + 10
        while True:
            rows = self.tmux("list-panes", "-s", "-t", "=" + name + ":", "-F", "#{window_name}|#{pane_current_path}").stdout.splitlines()
            found: dict = {}
            for row in rows:
                window, folder = row.split("|", 1)
                if folder in by_folder:
                    found.setdefault(window, []).append(by_folder[folder])
            if sum(len(jobs) for jobs in found.values()) == len(rows) or time.time() > deadline:
                return {window: sorted(jobs) for window, jobs in found.items()}
            time.sleep(0.05)

    def tab_manifest(self, shape: list) -> dict:
        """Claude jobs in tabs: shape lists the jobs of each tab. The first tab is fleet, the others tab1, tab2..."""
        manifest = self.manifest("SingleWindow", *["Claude"] * sum(shape))
        number = 0
        for tab, count in enumerate(shape):
            for _ in range(count):
                manifest["Jobs"][number]["Tab"] = "fleet" if tab == 0 else f"tab{tab}"
                number += 1
        return manifest

    def test_every_job_opens_in_its_planned_tab_whatever_the_tmux_indexes_are(self) -> None:
        # P5-1: the steps used window 0 and pane 0 first, so base-index 1 sent a job to another tab or lost it
        session = self.name("single")
        shapes = {
            "one tab, one job": [1],
            "one tab, four jobs": [4],
            "two tabs of two": [2, 2],
            "three tabs, the middle one a single job": [2, 1, 2],
        }
        for label, shape in shapes.items():
            with self.subTest(label):
                self.tmux("kill-server")
                manifest = self.tab_manifest(shape)
                code, out = self.launch(manifest)
                self.assertEqual((code, out), (0, f"tmux session ready: {session} (attach with: tmux attach -t {session})\n"))
                expected: dict = {}
                number = 0
                for tab, count in enumerate(shape):
                    expected["fleet" if tab == 0 else f"tab{tab}"] = [f"job-{number + i + 1}" for i in range(count)]
                    number += count
                self.assertEqual(self.pane_jobs(session), expected)
                self.assertEqual(af.tmux_session_jobs(session), [f"job-{i + 1}" for i in range(sum(shape))])

    def test_a_job_windows_launch_opens_each_job_in_its_own_session_whatever_the_tmux_indexes_are(self) -> None:
        manifest = self.manifest("JobWindows", "Claude", "Claude")
        code, out = self.launch(manifest)
        self.assertEqual(code, 0)
        for index in (1, 2):
            self.assertEqual(self.pane_jobs(self.name(f"job-{index}")), {f"job-{index}": [f"job-{index}"]})

    def test_clients_that_exit_at_once_in_other_places_are_reported_and_the_others_open(self) -> None:
        # S is a client that stays and Q one that exits at once, one letter for each job of a tab.
        session = self.name("single")
        cases = {
            # a later tab whose first client exits: its other panes open from a pane that is gone
            "later tab, first pane": (["S", "QS"], {"fleet": ["job-1"]}, ["job-3 did not open in tmux session {s}, because job-2 exited as soon as it started."]),
            "later tab of three, first pane": (["S", "QSS"], {"fleet": ["job-1"]}, ["job-3, job-4 did not open in tmux session {s}, because job-2 exited as soon as it started."]),
            # a middle tab that is one job: nothing opens from it, and the tabs after it still open
            "middle tab, one job": (["S", "Q", "SS"], {"fleet": ["job-1"], "tab2": ["job-3", "job-4"]}, []),
            "middle tab, two jobs": (["S", "QS", "S"], {"fleet": ["job-1"], "tab2": ["job-4"]}, ["job-3 did not open in tmux session {s}, because job-2 exited as soon as it started."]),
            # the second pane of a tab of four, which the fourth job opens from
            "later tab of four, second pane": (["S", "SQSS"], {"fleet": ["job-1"], "tab1": ["job-2", "job-4"]}, ["job-5 did not open in tmux session {s}, because job-3 exited as soon as it started."]),
        }
        for label, (shape, panes, lines) in cases.items():
            with self.subTest(label):
                self.tmux("kill-server")
                manifest = self.tab_manifest([len(tab) for tab in shape])
                number = 0
                for tab in shape:
                    for kind in tab:
                        manifest["Jobs"][number]["Client"] = "Claude" if kind == "S" else "Codex"
                        number += 1
                with self.exit_at_once():
                    code, out = self.launch(manifest)
                expected_lines = [line.format(s=session) for line in lines]
                printed = out.splitlines()
                self.assertEqual((code, printed[:-1]), (1 if lines else 0, expected_lines))
                self.assertTrue(printed[-1].startswith("tmux session ready"), out)
                self.assertEqual(self.pane_jobs(session), panes)
                unopened = {name for line in expected_lines for name in line.split(" did not open")[0].split(", ")}
                recorded = af.tmux_session_jobs(session)
                self.assertEqual(recorded, [job["Id"] for job in manifest["Jobs"] if job["Id"] not in unopened])

    def test_a_client_path_with_a_space_runs_without_arguments(self) -> None:
        # O-1: a command of one argument goes through the shell, which splits the path at the space
        folder = self.root / "my client"
        folder.mkdir()
        marker = folder / "ran"
        client = folder / "agy"
        client.write_text(f'#!/bin/sh\necho "$0" > "{marker}"\nexec sleep 300\n', encoding="utf-8")
        client.chmod(client.stat().st_mode | stat.S_IXUSR)
        manifest = {
            "DefaultMode": "Jobs", "JobsLayout": "SingleWindow", "Antigravity": str(client),
            "Jobs": [{"Id": "job-1", "Client": "Antigravity", "Directory": str(self.worktrees[0])}],
        }
        self.assertEqual(self.launch(manifest)[0], 0)
        self.wait_for(marker)
        self.assertEqual(marker.read_text(encoding="utf-8").strip(), str(client))
        marker.unlink()
        # and the tab that --open-tab adds
        manifest_path = self.root / "manifest.json"
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        af.open_tab(manifest, self.install, "Antigravity", directory=str(self.worktrees[4]), manifest_path=manifest_path)
        self.wait_for(marker)
        self.assertEqual(marker.read_text(encoding="utf-8").strip(), str(client))

    def test_a_job_env_value_of_empty_removes_the_variable_for_the_client(self) -> None:
        # D-1: "" means unset, as on Windows and as OllamaEnv. The client prints the value of each variable, or "unset".
        # The tmux server is started by the launch, so it takes AF_KEEP from this process, as a user's shell would give it.
        marker = self.root / "env-seen"
        client = self.stub("envprobe", 'echo "${AF_KEEP-unset}|${AF_SET-unset}|${AF_NEW-unset}" > "' + str(marker) + '"\nexec sleep 300')
        manifest = {
            "DefaultMode": "Jobs", "JobsLayout": "SingleWindow", "Antigravity": str(client),
            "Jobs": [{"Id": "job-1", "Client": "Antigravity", "Directory": str(self.worktrees[0]), "Env": {"AF_KEEP": "", "AF_SET": "value", "AF_NEW": ""}}],
        }
        with mock.patch.dict(os.environ, {"AF_KEEP": "from the shell"}):
            self.assertEqual(self.launch(manifest)[0], 0)
        self.wait_for(marker)
        self.assertEqual(marker.read_text(encoding="utf-8").strip(), "unset|value|unset")

    def wait_for(self, path: Path) -> None:
        deadline = time.time() + 10
        while not path.exists():
            self.assertLess(time.time(), deadline, f"{path} was not made")
            time.sleep(0.05)

    def test_a_folder_name_with_a_hash_is_a_folder_for_tmux(self) -> None:
        # O-2: tmux expands formats in -c, so C#Projects was another folder, and #(command) would have run
        old = os.getcwd()
        os.chdir(self.root)  # where the tmux server, which runs a stray command, would start it
        self.addCleanup(os.chdir, old)
        odd = {"C#Projects": self.root / "C#Projects", "run": self.root / "x#(echo ran>HIT)y"}
        for path in odd.values():
            self.git("-C", str(self.repo), "worktree", "add", "-q", "--detach", str(path))
        manifest = self.manifest("SingleWindow", "Claude", "Claude")
        manifest["Jobs"][0]["Directory"] = str(odd["C#Projects"])
        manifest["Jobs"][1]["Directory"] = str(odd["run"])
        self.assertEqual(self.launch(manifest)[0], 0)
        session = self.name("single")
        deadline = time.time() + 10
        while True:
            folders = sorted(self.tmux("list-panes", "-s", "-t", "=" + session + ":", "-F", "#{pane_current_path}").stdout.splitlines())
            if folders == sorted(str(path) for path in odd.values()) or time.time() > deadline:
                break
            time.sleep(0.05)
        self.assertEqual(folders, sorted(str(path) for path in odd.values()))
        self.assertFalse((self.root / "HIT").exists())
        # --open-tab: the folder and the title
        manifest_path = self.root / "manifest.json"
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        af.open_tab(manifest, self.install, "Claude", directory=str(self.worktrees[4]), tab_title="feat#{session_name}", manifest_path=manifest_path)
        self.assertEqual(self.tmux("list-windows", "-t", "=" + session + ":", "-F", "#{window_name}").stdout.split()[-1], "feat#{session_name}")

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
            # an empty value makes the key an argument of its own (env -u K;), which ended the tmux command and crashed with a traceback
            "Env key, unset": (lambda m: m["Jobs"][0].update(Env={"K;": ""}), "The Jobs Env key K; for job-1 cannot end with a semicolon"),
            "Env key, set": (lambda m: m["Jobs"][0].update(Env={"K;": "v"}), "The Jobs Env key K; for job-1 cannot end with a semicolon"),
            "lone semicolon Env key": (lambda m: m["Jobs"][0].update(Env={";": ""}), "The Jobs Env key ; for job-1 cannot end with a semicolon"),
            # env read this as an option, so the client never started and the launch still said that the session was ready
            "Env key with a dash": (lambda m: m["Jobs"][0].update(Env={"-x": "v"}), "The Jobs Env key -x for job-1 cannot start with '-'"),
            "Env key with a dash, unset": (lambda m: m["Jobs"][0].update(Env={"-x": ""}), "The Jobs Env key -x for job-1 cannot start with '-'"),
            "Env NUL": (lambda m: m["Jobs"][0].update(Env={"K": "a\x00b"}), "The Jobs Env for job-1 cannot contain a NUL character"),
            "Args NUL": (lambda m: m["Jobs"][0].update(Args=["a\x00b"]), "A Jobs Args entry for job-1 cannot contain a NUL character"),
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
        # %H would show the hour, and -x would be read as an option, without the doubled % and the -- of tmux_attach
        for text in ("note;", "note\\;", "#1;", ";", "a;b", "100% at %H", "%%", "-x", "-d 5", "--"):
            with self.subTest(text):
                shown = self.tmux("display-message", "-p", "--", af.tmux_text(text))
                self.assertEqual(shown.stdout, text + "\n")
                self.assertEqual(shown.stderr, "")

    def test_env_keys_and_values_with_other_special_characters_reach_the_client_as_written(self) -> None:
        # The kinds that are not refused must work: a name with a space, a newline, #, % or a semicolon inside, and the same for a value.
        marker = self.root / "env-keys"
        keys = ["A B", "A\nB", "A#(touch HIT)B", "A%HB", "A;B", ";A", "UNSET ME", "A\\"]
        (self.root / "keys.json").write_text(json.dumps(keys), encoding="utf-8")
        # The client is a Python file and not a shell script, because a shell does not pass on a name that is not an identifier.
        script = (
            "#!/usr/bin/env python3\n"
            "import json, os, sys\n"
            f"keys = json.load(open({str(self.root / 'keys.json')!r}))\n"
            f"with open({str(marker) + '.tmp'!r}, 'w') as handle:\n"
            "    json.dump({'vars': {k: os.environ.get(k) for k in keys}, 'argv': sys.argv[1:]}, handle)\n"
            f"os.replace({str(marker) + '.tmp'!r}, {str(marker)!r})\n"  # the test reads the file only when it is whole
            "os.execvp('sleep', ['sleep', '300'])\n"
        )
        client = self.root / "envkeys"
        client.write_text(script, encoding="utf-8")
        client.chmod(client.stat().st_mode | stat.S_IXUSR)
        wanted = {key: f"v:{key}" for key in keys[:-2]}
        env = {**wanted, "UNSET ME": "", "A\\": "x"}
        args = ["%H", "#(touch HIT)", "-x", "a\nb", ""]
        manifest = {
            "DefaultMode": "Jobs", "JobsLayout": "SingleWindow", "Antigravity": str(client),
            "Jobs": [{"Id": "job-1", "Client": "Antigravity", "Directory": str(self.worktrees[0]), "Env": env, "Args": args}],
        }
        with mock.patch.dict(os.environ, {"UNSET ME": "from the shell"}):
            self.assertEqual(self.launch(manifest)[0], 0)
        self.wait_for(marker)
        seen = json.loads(marker.read_text(encoding="utf-8"))
        self.assertEqual(seen, {"vars": {**wanted, "UNSET ME": None, "A\\": "x"}, "argv": args})
        self.assertFalse((self.root / "HIT").exists())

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
        # a later launch opens every selected job in a window of it, beside the tab
        code, out = self.launch(manifest)
        self.assertEqual((code, out), (0, f"tmux session ready: {session} (attach with: tmux attach -t {session})\n"))
        self.assertEqual(sorted(af.tmux_session_jobs(session)), ["job-1", "job-2"])
        self.assertEqual(self.window_panes(session), [1, 2])
        self.assertEqual(self.states(manifest), ["observed"] * 2)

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


class RealTmuxBaseIndexTests(RealTmuxTests):
    TMUX_CONF = "set -g base-index 1\n"


class RealTmuxPaneBaseIndexTests(RealTmuxTests):
    TMUX_CONF = "setw -g pane-base-index 1\n"


class RealTmuxBothIndexTests(RealTmuxTests):
    TMUX_CONF = "set -g base-index 1\nsetw -g pane-base-index 1\n"


class RealTmuxRenumberTests(RealTmuxTests):
    TMUX_CONF = "set -g renumber-windows on\n"


if __name__ == "__main__":
    unittest.main()
