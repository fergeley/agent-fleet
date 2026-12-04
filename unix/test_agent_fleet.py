#!/usr/bin/env python3
"""Unit tests for the macOS/Linux (tmux) Agent Fleet 2.1.0 backend."""

from __future__ import annotations

import contextlib
import io
import json
import os
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import agent_fleet as af


class AgentFleetUnixTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.repo = self.root / "repo"
        self.wt1 = self.root / "wt1"
        self.wt2 = self.root / "wt2"
        self.wt3 = self.root / "wt3"
        self.wt4 = self.root / "wt4"
        self.wt5 = self.root / "wt5"
        self.wt6 = self.root / "wt6"
        subprocess.run(["git", "init", "-q", "-b", "main", str(self.repo)], check=True)
        subprocess.run(["git", "-C", str(self.repo), "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-q", "--allow-empty", "-m", "init"], check=True)
        for wt in (self.wt1, self.wt2, self.wt3, self.wt4, self.wt5, self.wt6):
            subprocess.run(["git", "-C", str(self.repo), "worktree", "add", "-q", "--detach", str(wt)], check=True)
        self.bin_dir = self.root / "bin"
        self.bin_dir.mkdir()
        self.cli = self.bin_dir / "tool"
        self.cli.write_text("#!/usr/bin/env sh\nexit 0\n", encoding="utf-8")
        self.cli.chmod(self.cli.stat().st_mode | stat.S_IXUSR)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def base_manifest(self) -> dict:
        return {
            "DefaultMode": "Jobs",
            "JobsLayout": "SingleWindow",
            "Codex": str(self.cli),
            "Claude": str(self.cli),
            "Antigravity": str(self.cli),
            "OpenCode": str(self.cli),
            "Jobs": [
                {"Id": "job-1", "Client": "Codex", "Directory": str(self.wt1)},
                {"Id": "job-2", "Client": "Claude", "Directory": str(self.wt2), "Args": ["agents", "--cwd", str(self.wt2)], "Env": {"FOO": "bar"}},
                {"Id": "job-3", "Client": "Antigravity", "Directory": str(self.wt3)},
                {"Id": "job-4", "Client": "OpenCode", "Directory": str(self.wt4)},
            ],
        }

    def test_single_window_and_custom_args_env(self) -> None:
        plan = af.build_launch_plan(self.base_manifest(), self.root / "install")
        self.assertEqual(plan["Layout"], "SingleWindow")
        self.assertEqual(len(plan["Sessions"]), 1)
        cmds = plan["Sessions"][0]["TmuxCommands"]
        self.assertEqual(cmds[0][0], "new-session")
        self.assertEqual(cmds[-1][0], "select-layout")
        jobs = plan["Sessions"][0]["Jobs"]
        self.assertEqual(jobs[0]["NativeArguments"], ["agents"])
        self.assertEqual(jobs[1]["NativeArguments"], ["agents", "--cwd", str(self.wt2)])
        self.assertEqual(jobs[2]["NativeArguments"], [])
        pane2_cmd = af.build_pane_command(jobs[1])
        self.assertEqual(pane2_cmd[:3], ["env", "FOO=bar", str(self.cli)])

    def test_multi_tab_single_window_and_limits(self) -> None:
        m = self.base_manifest()
        m["TabColors"] = {"hub": "#1e66f5", "agy": "#40a02b"}
        for j in m["Jobs"]:
            j["Tab"] = "hub"
        m["Jobs"].append({"Id": "job-5", "Tab": "agy", "Client": "Antigravity", "Directory": str(self.wt5)})
        m["Jobs"].append({"Id": "job-6", "Tab": "agy", "Client": "Antigravity", "Directory": str(self.wt6)})
        plan = af.build_launch_plan(m, self.root / "install")
        self.assertEqual(len(plan["Tabs"]), 2)
        cmds = plan["Sessions"][0]["TmuxCommands"]
        self.assertTrue(any(c[0] == "new-window" and "-n" in c and "agy" in c for c in cmds))

        bad_hex = self.base_manifest()
        bad_hex["TabColors"] = {"fleet": "blue"}
        with self.assertRaisesRegex(ValueError, "RRGGBB"):
            af.validate_manifest(bad_hex)

        over_tab = self.base_manifest()
        over_tab["Jobs"].append({"Id": "job-5", "Client": "Antigravity", "Directory": str(self.wt5)})
        with self.assertRaisesRegex(ValueError, "4 panes per tab"):
            af.validate_manifest(over_tab)

    def test_rejects_git_dir_in_job_env(self) -> None:
        bad = self.base_manifest()
        bad["Jobs"][0]["Env"] = {"GIT_DIR": "/tmp/other"}
        with self.assertRaisesRegex(ValueError, "Git source"):
            af.validate_manifest(bad)

    def test_job_windows_layout(self) -> None:
        m = self.base_manifest()
        m["JobsLayout"] = "JobWindows"
        plan = af.build_launch_plan(m, self.root / "install")
        self.assertEqual(len(plan["Sessions"]), 4)

    def test_worktree_copy_files_and_guards(self) -> None:
        (self.repo / ".env").write_text("SECRET=ok\n", encoding="utf-8")
        (self.repo / ".worktreeinclude").write_text(".env\n", encoding="utf-8")

        # Ignored without opt-in
        wt_no_opt = self.root / "wt-no-opt"
        res_no = af.new_worktree(str(self.repo), str(wt_no_opt), base_ref="HEAD", branch="feat/noopt")
        self.assertEqual(res_no["CopiedFiles"], [])
        self.assertFalse((wt_no_opt / ".env").exists())

        # Copied with manifest WorktreeCopyFiles or AllowWorktreeInclude
        wt_opt = self.root / "wt-opt"
        res_opt = af.new_worktree(str(self.repo), str(wt_opt), base_ref="HEAD", branch="feat/opt", manifest={"AllowWorktreeInclude": True})
        self.assertEqual(res_opt["CopiedFiles"], [".env"])
        self.assertEqual((wt_opt / ".env").read_text(encoding="utf-8"), "SECRET=ok\n")

        # Reject traversal, absolute path, .git/, wildcards
        for bad_rel in ("../outside", "/etc/passwd", ".git/config", "*.env"):
            with self.assertRaises(ValueError):
                af.get_relative_copy_paths(self.repo, manifest={"WorktreeCopyFiles": [bad_rel]})

    def test_worktree_is_locked_at_checkout_only_when_requested(self) -> None:
        hooks = self.root / "checkout-hooks"
        hooks.mkdir()
        checkout_hook = hooks / "post-checkout"
        checkout_hook.write_text(
            '#!/bin/sh\nif test -f "$(git rev-parse --git-path locked)"; then\n'
            '    printf locked >lock-at-checkout\nelse\n    printf unlocked >lock-at-checkout\nfi\n',
            encoding="utf-8",
        )
        checkout_hook.chmod(0o755)
        subprocess.run(["git", "-C", str(self.repo), "config", "core.hooksPath", str(hooks)], check=True)

        for lock, expected in [(True, "locked"), (False, "unlocked")]:
            wt = self.root / expected
            result = af.new_worktree(str(self.repo), str(wt), base_ref="HEAD", lock=lock)
            self.assertEqual(result["Locked"], lock)
            self.assertEqual((wt / "lock-at-checkout").read_text(encoding="utf-8"), expected)

    def test_clean_worktree_guards_and_removal(self) -> None:
        install = self.root / "install"
        install.mkdir(parents=True, exist_ok=True)
        mp = self.root / "manifest.json"
        mp.write_text(json.dumps(self.base_manifest()), encoding="utf-8")

        # Main repo rejected
        with self.assertRaisesRegex(ValueError, "main Git repository"):
            af.clean_worktree(str(self.repo), install, manifest_path=mp)

        # Configured job rejected
        with self.assertRaisesRegex(ValueError, "configured in Agent Fleet"):
            af.clean_worktree(str(self.wt1), install, manifest_path=mp)

        # Ad-hoc worktree: dirty rejected unless force; dry-run preserves; merged removes
        wt_adhoc = self.root / "wt-adhoc"
        af.new_worktree(str(self.repo), str(wt_adhoc), base_ref="HEAD", branch="feat/adhoc", lock=True)
        (wt_adhoc / "untracked.txt").write_text("x", encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "uncommitted changes"):
            af.clean_worktree(str(wt_adhoc), install, manifest_path=mp)
        (wt_adhoc / "untracked.txt").unlink()

        # Dry run succeeds without removing
        dry = af.clean_worktree(str(wt_adhoc), install, dry_run=True, manifest_path=mp)
        self.assertEqual(dry["Result"], "dry-run")
        self.assertTrue(dry["Locked"])
        self.assertTrue(wt_adhoc.is_dir())

        # Real removal unlocks and deletes cleanly
        rem = af.clean_worktree(str(wt_adhoc), install, manifest_path=mp)
        self.assertEqual(rem["Result"], "removed")
        self.assertTrue(rem["WasLocked"])
        self.assertFalse(wt_adhoc.exists())

    def test_open_tab_and_profile_isolation(self) -> None:
        install = self.root / "install"
        mp = self.root / "manifest.json"
        m = self.base_manifest()
        mp.write_text(json.dumps(m), encoding="utf-8")

        # Collision with configured job rejected
        with self.assertRaisesRegex(ValueError, "already owned"):
            af.open_tab(m, install, "Antigravity", directory=str(self.wt1), manifest_path=mp, plan_only=True)

        # Plan-only on unused worktree succeeds
        wt_free = self.root / "wt-free"
        af.new_worktree(str(self.repo), str(wt_free), base_ref="HEAD", branch="feat/free")
        plan = af.open_tab(m, install, "Antigravity", directory=str(wt_free), manifest_path=mp, plan_only=True)
        self.assertEqual(plan["Result"], "planned")
        self.assertNotEqual(af.tmux_session_name(install, "single"), af.tmux_session_name(install, "single", profile="work"))

    def test_git_status_and_dispatch_queue_watch(self) -> None:
        (self.wt1 / "dirty.txt").write_text("x", encoding="utf-8")
        st = af.git_status(str(self.wt1))
        self.assertEqual(st["State"], "observed")
        self.assertEqual(st["DirtyCount"], 1)
        m = self.base_manifest()
        with mock.patch("subprocess.run") as mock_run:
            mock_run.return_value = mock.Mock(returncode=0, stdout="bg-123\n", stderr="")
            res = af.dispatch_task(m, self.root / "install", "Claude", str(self.wt2), "fix bug", model="sonnet", name="bugfix")
            self.assertEqual(res["Result"], "dispatched")
            qres = af.queue_message(m, "bugfix", "run tests", resume=True)
            self.assertEqual(qres["Result"], "queued")

        watch_out = af.format_status_watch(af.status_snapshot(m, self.root / "install", profile="work"))
        self.assertIn("profile: work", watch_out)
        self.assertIn("job-1", watch_out)

    def test_update_source_routing(self) -> None:
        repo, transport, prefix = af.update_source({})
        self.assertEqual((repo, transport, prefix), ("fergeley/agent-fleet", "https", ""))


STUB_OLLAMA = """import os, socket, sys, time
host, _, port = os.environ["OLLAMA_HOST"].rpartition(":")
with open(os.environ["STUB_RECORD"], "a") as handle:
    handle.write(str(os.getpid()) + "\\n")
server = socket.socket()
server.bind((host, int(port)))
server.listen(128)
time.sleep(60)
"""


def free_port() -> int:
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def scripted(lines: list) -> tuple:
    """Return a read_line function fed from lines, and the list that collects written output."""
    feed = iter(lines)
    out: list = []

    def read_line(prompt: str = "") -> str:
        try:
            item = next(feed)
        except StopIteration:
            raise AssertionError("The prompt asked for more input than the test supplied.")
        if isinstance(item, BaseException):
            raise item
        return item

    return read_line, out


class LaunchSelectorTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.tmp = tempfile.TemporaryDirectory()
        cls.root = Path(cls.tmp.name)
        cls.repo = cls.root / "repo"
        subprocess.run(["git", "init", "-q", "-b", "main", str(cls.repo)], check=True)
        subprocess.run(["git", "-C", str(cls.repo), "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-q", "--allow-empty", "-m", "init"], check=True)
        cls.worktrees = []
        for i in range(1, 4):
            wt = cls.root / f"wt{i}"
            subprocess.run(["git", "-C", str(cls.repo), "worktree", "add", "-q", "--detach", str(wt)], check=True)
            cls.worktrees.append(wt)
        cls.cli = cls.root / "tool"
        cls.cli.write_text("#!/usr/bin/env sh\nexit 0\n", encoding="utf-8")
        cls.cli.chmod(cls.cli.stat().st_mode | stat.S_IXUSR)

    @classmethod
    def tearDownClass(cls) -> None:
        cls.tmp.cleanup()

    def setUp(self) -> None:
        self.work = Path(tempfile.mkdtemp(dir=str(self.root)))
        self.install = self.work / "install"
        self.procs: list = []
        self.addCleanup(self.stop_procs)

    def stop_procs(self) -> None:
        for proc in self.procs:
            if proc.poll() is None:
                proc.terminate()
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=10)

    def manifest(self) -> dict:
        return {
            "DefaultMode": "Jobs",
            "JobsLayout": "SingleWindow",
            "Codex": str(self.cli),
            "Claude": str(self.cli),
            "Antigravity": str(self.cli),
            "Jobs": [
                {"Id": "job-1", "Client": "Codex", "Directory": str(self.worktrees[0])},
                {"Id": "job-2", "Client": "Claude", "Directory": str(self.worktrees[1])},
                {"Id": "job-3", "Client": "Antigravity", "Directory": str(self.worktrees[2])},
            ],
        }

    def write_manifest(self, manifest: dict) -> Path:
        path = self.work / "manifest.json"
        path.write_text(json.dumps(manifest), encoding="utf-8")
        return path

    def prefs_path(self, profile: str = "") -> Path:
        return af.launch_preferences_path(self.install, profile)

    def save_prefs(self, jobs: dict, ollama: bool = False, dont_ask: bool = False, profile: str = "") -> None:
        af.write_launch_preferences(self.prefs_path(profile), {"Jobs": jobs, "Ollama": ollama, "DontAskAgain": dont_ask})

    def ollama_stub(self, port: int) -> tuple:
        """Return a manifest with an Ollama stub on a free port and a popen that records each run."""
        stub_exe = self.work / "ollama"
        stub_exe.write_text("placeholder\n", encoding="utf-8")
        stub_exe.chmod(0o755)
        stub_script = self.work / "stub_ollama.py"
        stub_script.write_text(STUB_OLLAMA, encoding="utf-8")
        record = self.work / "ollama-runs.txt"
        manifest = self.manifest()
        manifest["Ollama"] = str(stub_exe)
        manifest["OllamaEnv"] = {"OLLAMA_HOST": f"127.0.0.1:{port}", "STUB_RECORD": str(record)}

        def popen(cmd, **kwargs):
            self.assertEqual(cmd, [os.path.normpath(str(stub_exe)), "serve"])
            proc = subprocess.Popen([sys.executable, str(stub_script), "serve"], **kwargs)
            self.procs.append(proc)
            return proc

        return manifest, popen, record

    # preferences

    def test_preferences_path_and_round_trip(self) -> None:
        self.assertEqual(self.prefs_path(), self.install / "launch-preferences.json")
        self.assertEqual(self.prefs_path("work"), self.install / "profiles" / "work" / "launch-preferences.json")
        self.assertIsNone(af.read_launch_preferences(self.prefs_path()))
        self.save_prefs({"job-1": True, "job-2": False}, ollama=True, dont_ask=True)
        raw = json.loads(self.prefs_path().read_text(encoding="utf-8"))
        self.assertEqual(raw["SchemaVersion"], 1)
        self.assertEqual(raw["Jobs"], {"job-1": True, "job-2": False})
        self.assertEqual(raw["Services"], {"Ollama": True})
        self.assertTrue(raw["DontAskAgain"])
        self.assertRegex(raw["SavedAtUtc"], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$")
        self.assertEqual([p.name for p in self.install.iterdir()], ["launch-preferences.json"])
        prefs = af.read_launch_preferences(self.prefs_path())
        self.assertEqual((prefs["DontAskAgain"], prefs["Jobs"], prefs["Services"]), (True, {"job-1": True, "job-2": False}, {"Ollama": True}))

    def test_invalid_preferences_raise_and_are_ignored_by_the_selection(self) -> None:
        bad_documents = [
            "not json",
            "[]",
            '{"SchemaVersion": 2}',
            '{"SchemaVersion": true}',
            '{"SchemaVersion": 1, "Jobs": []}',
            '{"SchemaVersion": 1, "Jobs": {"Job 1": true}}',
            '{"SchemaVersion": 1, "Jobs": {"job-1": "yes"}}',
            '{"SchemaVersion": 1, "Services": {"Ollama": 1}}',
            '{"SchemaVersion": 1, "DontAskAgain": "no"}',
        ]
        self.install.mkdir(parents=True)
        for text in bad_documents:
            self.prefs_path().write_text(text, encoding="utf-8")
            with self.assertRaises(ValueError, msg=text):
                af.read_launch_preferences(self.prefs_path())
        # an invalid file is treated as no preferences, even when it looks like DontAskAgain
        self.prefs_path().write_text('{"SchemaVersion": 2, "DontAskAgain": true}', encoding="utf-8")
        self.assertIsNone(af.read_launch_preferences_or_none(self.prefs_path()))
        called = []
        outcome = af.run_launch_selection(self.manifest(), self.install, interactive=True, selector=lambda model: called.append(model) or None)
        self.assertEqual(outcome["Reason"], "cancelled")
        self.assertEqual(len(called), 1)

    def test_missing_optional_keys_default_and_new_jobs_are_selected(self) -> None:
        self.install.mkdir(parents=True)
        self.prefs_path().write_text('{"SchemaVersion": 1, "Jobs": {"job-2": false}}', encoding="utf-8")
        prefs = af.read_launch_preferences(self.prefs_path())
        self.assertFalse(prefs["DontAskAgain"])
        self.assertEqual(prefs["Services"], {"Ollama": False})
        selection = af.launch_selection(self.manifest(), prefs)
        self.assertEqual(selection["Source"], "saved")
        self.assertEqual(selection["SelectedJobs"], ["job-1", "job-3"])
        self.assertEqual(selection["SkippedJobs"], ["job-2"])
        default = af.launch_selection(self.manifest(), None)
        self.assertEqual(default["Source"], "default")
        self.assertEqual((default["SelectedJobs"], default["SkippedJobs"], default["Ollama"], default["DontAskAgain"]), (["job-1", "job-2", "job-3"], [], False, False))

    # run_launch_selection

    def test_first_run_prompts_and_saves_preferences(self) -> None:
        seen = []

        def selector(model):
            seen.append(model)
            return {"Jobs": {"job-1": True, "job-2": False, "job-3": True}, "Ollama": False, "DontAskAgain": False}

        outcome = af.run_launch_selection(self.manifest(), self.install, interactive=True, selector=selector)
        self.assertEqual(outcome, {"Result": "launch", "Prompted": True, "Reason": "selected"})
        self.assertEqual([j["Id"] for j in seen[0]["Jobs"]], ["job-1", "job-2", "job-3"])
        self.assertTrue(all(j["Checked"] for j in seen[0]["Jobs"]))
        self.assertEqual(seen[0]["Jobs"][1], {"Id": "job-2", "Client": "Claude", "Tab": "fleet", "Checked": True})
        self.assertFalse(seen[0]["DontAskAgain"])
        prefs = af.read_launch_preferences(self.prefs_path())
        self.assertEqual(prefs["Jobs"], {"job-1": True, "job-2": False, "job-3": True})

    def test_ollama_is_forced_off_when_unavailable(self) -> None:
        manifest = self.manifest()
        manifest["Ollama"] = str(self.work / "missing-ollama")
        seen = []
        af.run_launch_selection(manifest, self.install, interactive=True, selector=lambda model: seen.append(model) or {"Jobs": {}, "Ollama": True, "DontAskAgain": False})
        self.assertFalse(seen[0]["Ollama"]["Available"])
        self.assertIn("missing-ollama", seen[0]["Ollama"]["Note"])
        prefs = af.read_launch_preferences(self.prefs_path())
        self.assertEqual(prefs["Services"], {"Ollama": False})
        self.assertEqual(prefs["Jobs"], {"job-1": False, "job-2": False, "job-3": False})

    def test_dont_ask_again_skips_the_selector(self) -> None:
        self.save_prefs({"job-1": True, "job-2": False, "job-3": True}, dont_ask=True)
        selector = mock.Mock()
        outcome = af.run_launch_selection(self.manifest(), self.install, interactive=True, selector=selector)
        self.assertEqual(outcome, {"Result": "launch", "Prompted": False, "Reason": "remembered"})
        selector.assert_not_called()

    def test_force_select_overrides_dont_ask_and_shows_saved_state(self) -> None:
        self.save_prefs({"job-1": True, "job-2": False, "job-3": True}, dont_ask=True)
        seen = []
        outcome = af.run_launch_selection(
            self.manifest(), self.install, force_select=True, interactive=True,
            selector=lambda model: seen.append(model) or {"Jobs": {"job-1": True, "job-2": True, "job-3": True}, "Ollama": False, "DontAskAgain": False},
        )
        self.assertEqual(outcome["Reason"], "selected")
        self.assertTrue(seen[0]["DontAskAgain"])
        self.assertEqual([j["Checked"] for j in seen[0]["Jobs"]], [True, False, True])
        self.assertFalse(af.read_launch_preferences(self.prefs_path())["DontAskAgain"])

    def test_cancel_writes_nothing(self) -> None:
        outcome = af.run_launch_selection(self.manifest(), self.install, interactive=True, selector=lambda model: None)
        self.assertEqual(outcome, {"Result": "cancel", "Prompted": True, "Reason": "cancelled"})
        self.assertFalse(self.prefs_path().exists())

    def test_non_interactive_never_prompts(self) -> None:
        selector = mock.Mock()
        outcome = af.run_launch_selection(self.manifest(), self.install, interactive=False, selector=selector)
        self.assertEqual(outcome, {"Result": "launch", "Prompted": False, "Reason": "non-interactive"})
        with self.assertRaisesRegex(RuntimeError, "--select needs an interactive terminal"):
            af.run_launch_selection(self.manifest(), self.install, force_select=True, interactive=False, selector=selector)
        selector.assert_not_called()
        self.assertFalse(self.prefs_path().exists())

    def test_is_interactive_session_needs_tty_and_no_ci(self) -> None:
        def stream(tty: bool):
            return mock.Mock(isatty=mock.Mock(return_value=tty))

        for stdin_tty, stdout_tty, ci, expected in [
            (True, True, "", True), (True, True, "0", True), (True, True, "false", True),
            (True, True, "true", False), (True, True, "1", False), (False, True, "", False), (True, False, "", False),
        ]:
            with mock.patch.object(sys, "stdin", stream(stdin_tty)), mock.patch.object(sys, "stdout", stream(stdout_tty)), mock.patch.dict(os.environ, {"CI": ci}):
                self.assertEqual(af.is_interactive_session(), expected, (stdin_tty, stdout_tty, ci))

    # prompt_launch_selection

    def model(self, ollama_available: bool = True) -> dict:
        return {
            "Jobs": [
                {"Id": "job-1", "Client": "Codex", "Tab": "fleet", "Checked": True},
                {"Id": "job-2", "Client": "Claude", "Tab": "fleet", "Checked": True},
            ],
            "Ollama": {"Available": ollama_available, "Checked": False, "Note": "ollama was not found on PATH."},
            "DontAskAgain": False,
        }

    def prompt(self, lines: list, model: dict = None) -> tuple:
        read_line, _ = scripted(lines)
        out: list = []
        result = af.prompt_launch_selection(model or self.model(), read_line=read_line, write=out.append)
        return result, "\n".join(out)

    def test_prompt_toggle_and_launch(self) -> None:
        result, shown = self.prompt(["1", ""])
        self.assertEqual(result, {"Jobs": {"job-1": False, "job-2": True}, "Ollama": False, "DontAskAgain": False})
        self.assertIn("1. [x] job-1 (Codex)", shown)
        self.assertIn("1. [ ] job-1 (Codex)", shown)
        self.assertIn("Start headless ollama serve", shown)
        self.assertIn("Do not ask again (remember my choices)", shown)
        self.assertIn("q to cancel", shown)
        result, _ = self.prompt(["1 2,3", ""])
        self.assertEqual(result, {"Jobs": {"job-1": False, "job-2": False}, "Ollama": True, "DontAskAgain": False})

    def test_prompt_refuses_an_empty_selection(self) -> None:
        result, shown = self.prompt(["1 2", "", "2", ""])
        self.assertIn("Nothing is selected", shown)
        self.assertEqual(result["Jobs"], {"job-1": False, "job-2": True})

    def test_prompt_dont_ask_by_number_or_letter(self) -> None:
        self.assertTrue(self.prompt(["4", ""])[0]["DontAskAgain"])
        self.assertTrue(self.prompt(["d", ""])[0]["DontAskAgain"])
        self.assertFalse(self.prompt(["d", "d", ""])[0]["DontAskAgain"])

    def test_prompt_cancel_and_unknown_input(self) -> None:
        self.assertIsNone(self.prompt(["q"])[0])
        self.assertIsNone(self.prompt([EOFError()])[0])
        self.assertIsNone(self.prompt([KeyboardInterrupt()])[0])
        result, shown = self.prompt(["banana", "9", ""])
        self.assertIn("Unknown entry 'banana'", shown)
        self.assertIn("Unknown entry '9'", shown)
        self.assertEqual(result["Jobs"], {"job-1": True, "job-2": True})

    def test_prompt_unavailable_ollama_cannot_be_toggled(self) -> None:
        result, shown = self.prompt(["3", ""], self.model(ollama_available=False))
        self.assertFalse(result["Ollama"])
        self.assertIn("unavailable: ollama was not found on PATH.", shown)
        self.assertIn("Ollama cannot be started", shown)

    # plan, status, main

    def test_build_launch_plan_with_job_subset(self) -> None:
        manifest = self.manifest()
        plan = af.build_launch_plan(manifest, self.install, job_ids=["job-1", "job-3"])
        self.assertEqual([j["Id"] for j in plan["Sessions"][0]["Jobs"]], ["job-1", "job-3"])
        self.assertEqual(plan["Tabs"], [{"Tab": "fleet", "JobIds": ["job-1", "job-3"]}])
        everything = af.build_launch_plan(manifest, self.install)
        self.assertEqual(len(everything["Sessions"][0]["Jobs"]), 3)
        empty = af.build_launch_plan(manifest, self.install, job_ids=[])
        self.assertEqual(empty["Sessions"], [])
        manifest["JobsLayout"] = "JobWindows"
        self.assertEqual(len(af.build_launch_plan(manifest, self.install, job_ids=["job-2"])["Sessions"]), 1)
        self.assertEqual(af.build_launch_plan(manifest, self.install, job_ids=[])["Sessions"], [])

    def test_validate_manifest_subset_keeps_tab_limit_validation(self) -> None:
        manifest = self.manifest()
        manifest["Jobs"].extend({"Id": f"extra-{i}", "Client": "Codex", "Directory": str(self.worktrees[0])} for i in range(2))
        with self.assertRaisesRegex(ValueError, "4 panes per tab"):
            af.validate_manifest(manifest, job_ids=["job-1"])

    def run_main(self, argv: list) -> tuple:
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = af.main(argv)
        return code, out.getvalue(), err.getvalue()

    def main_args(self, manifest: dict, *extra: str) -> list:
        return ["--manifest", str(self.write_manifest(manifest)), "--install-root", str(self.install), *extra]

    def test_print_plan_and_status_use_the_saved_selection(self) -> None:
        self.save_prefs({"job-1": True, "job-2": False, "job-3": True})
        manifest = self.manifest()
        code, out, _ = self.run_main(self.main_args(manifest, "--print-plan"))
        plan = json.loads(out)
        self.assertEqual(code, 0)
        self.assertEqual([j["Id"] for j in plan["Sessions"][0]["Jobs"]], ["job-1", "job-3"])
        self.assertEqual(plan["Launch"]["Selection"], "saved")
        self.assertEqual(plan["Launch"]["SkippedJobs"], ["job-2"])
        self.assertEqual(plan["Launch"]["Services"]["Ollama"]["State"], "disabled")
        # a single job ignores the saved selection
        _, out, _ = self.run_main(self.main_args(manifest, "--print-plan", "--job", "job-2"))
        single = json.loads(out)
        self.assertEqual([j["Id"] for j in single["Sessions"][0]["Jobs"]], ["job-2"])
        self.assertNotIn("Launch", single)
        # zero selected jobs gives an empty plan
        self.save_prefs({"job-1": False, "job-2": False, "job-3": False})
        _, out, _ = self.run_main(self.main_args(manifest, "--print-plan"))
        self.assertEqual(json.loads(out)["Sessions"], [])

        code, out, _ = self.run_main(self.main_args(manifest, "--status", "--json", "--job", "job-1"))
        snap = json.loads(out)
        self.assertEqual([r["Id"] for r in snap["Jobs"]], ["job-1"])
        self.assertEqual(snap["Launch"]["SelectedJobs"], [])
        self.assertEqual(snap["Launch"]["SkippedJobs"], ["job-1", "job-2", "job-3"])
        self.save_prefs({"job-1": True, "job-2": False, "job-3": True})
        _, out, _ = self.run_main(self.main_args(manifest, "--status"))
        self.assertIn("Launch selection (saved): job-1, job-3; skipped: job-2", out)
        self.assertRegex(out, r"ollama serve: disabled \(127\.0\.0\.1:\d+\)")
        snap = af.status_snapshot(manifest, self.install)
        self.assertIn("ollama serve: disabled", af.format_status_watch(snap))

    def test_select_is_rejected_with_other_modes(self) -> None:
        manifest_args = self.main_args(self.manifest())
        for extra in (["--status"], ["--print-plan"], ["--job", "job-1"], ["--update"], ["--open-tab"], ["--queue"]):
            err = io.StringIO()
            with self.assertRaises(SystemExit) as caught, contextlib.redirect_stderr(err):
                af.main([*manifest_args, "--select", *extra])
            self.assertEqual(caught.exception.code, 2, extra)
            self.assertIn("--select", err.getvalue())

    def test_main_cancel_returns_zero_without_launching(self) -> None:
        with mock.patch.object(af, "is_interactive_session", return_value=True), \
                mock.patch.object(af, "prompt_launch_selection", return_value=None), \
                mock.patch.object(af, "launch_tmux") as tmux, mock.patch.object(af, "start_ollama_server") as ollama:
            code, _, _ = self.run_main(self.main_args(self.manifest()))
        self.assertEqual(code, 0)
        tmux.assert_not_called()
        ollama.assert_not_called()
        self.assertFalse(self.prefs_path().exists())

    def test_main_full_launch_applies_the_selection_and_starts_ollama_after_the_sessions(self) -> None:
        manifest = self.manifest()
        manifest["Ollama"] = str(self.cli)
        self.save_prefs({"job-1": True, "job-2": False, "job-3": True}, ollama=True, dont_ask=True)
        calls = mock.Mock()
        calls.start.return_value = {"State": "started", "Host": "127.0.0.1:1", "Message": ""}

        notices: list = []

        def fake_tmux(*args: object, **kwargs: object) -> int:
            calls.sessions_created()
            notices.append(kwargs["before_attach"]())
            calls.attached()
            return 0

        calls.tmux.side_effect = fake_tmux
        with mock.patch.object(af, "start_ollama_server", calls.start), mock.patch.object(af, "launch_tmux", calls.tmux):
            code, out, _ = self.run_main(self.main_args(manifest))
        self.assertEqual(code, 0)
        self.assertEqual([c[0] for c in calls.mock_calls], ["tmux", "sessions_created", "start", "attached"])
        self.assertEqual(calls.tmux.call_args.kwargs["job_ids"], ["job-1", "job-3"])
        self.assertIn("ollama serve: started", out)
        self.assertEqual(notices, [None])

        # an unavailable ollama is reported on stderr and does not stop the launch
        calls.reset_mock()
        calls.start.return_value = {"State": "unavailable", "Host": "127.0.0.1:1", "Message": "no binary"}
        with mock.patch.object(af, "start_ollama_server", calls.start), mock.patch.object(af, "launch_tmux", calls.tmux):
            code, _, err = self.run_main(self.main_args(manifest))
        self.assertEqual(code, 0)
        self.assertIn("no binary", err)
        self.assertEqual(notices[-1], "ollama serve unavailable: no binary")
        calls.tmux.assert_called_once()

    def test_launch_tmux_runs_before_attach_after_creating_sessions(self) -> None:
        order: list[str] = []

        def fake_run(cmd: list[str], **kwargs: object) -> subprocess.CompletedProcess:
            order.append("attach" if "attach-session" in cmd or "switch-client" in cmd else "create")
            return subprocess.CompletedProcess(cmd, 0)

        plan = {"Sessions": [{"SessionName": "fleet-a", "TmuxCommands": [["new-session", "-d", "-s", "fleet-a"], ["split-window", "-t", "fleet-a"]]}]}
        with mock.patch.object(af.shutil, "which", return_value="/usr/bin/tmux"), \
                mock.patch.object(af, "build_launch_plan", return_value=plan), \
                mock.patch.object(af, "tmux_has_session", return_value=False), \
                mock.patch.object(af.subprocess, "run", side_effect=fake_run), \
                mock.patch.object(af.sys.stdout, "isatty", return_value=True), \
                mock.patch.dict(af.os.environ, {"TMUX": ""}):
            code = af.launch_tmux(self.manifest(), self.install, job_ids=["job-1"], before_attach=lambda: order.append("services"))
        self.assertEqual(code, 0)
        self.assertEqual(order, ["create", "create", "services", "attach"])

    def test_main_select_without_a_terminal_exits_2_without_a_traceback(self) -> None:
        with mock.patch.object(af, "is_interactive_session", return_value=False), \
                mock.patch.object(af, "launch_tmux") as tmux:
            code, _, err = self.run_main(self.main_args(self.manifest(), "--select"))
        self.assertEqual(code, 2)
        self.assertIn("--select needs an interactive terminal.", err)
        self.assertNotIn("Traceback", err)
        tmux.assert_not_called()

    def test_main_with_no_selected_jobs_skips_tmux(self) -> None:
        self.save_prefs({"job-1": False, "job-2": False, "job-3": False}, ollama=False, dont_ask=True)
        with mock.patch.object(af, "launch_tmux") as tmux, mock.patch.object(af.shutil, "which", return_value=None):
            code, out, _ = self.run_main(self.main_args(self.manifest()))
        self.assertEqual(code, 0)
        tmux.assert_not_called()
        self.assertIn("No jobs are selected for this launch. Run agent-fleet --select to change the selection.", out)

    def test_main_job_launch_never_prompts(self) -> None:
        with mock.patch.object(af, "is_interactive_session", return_value=True), \
                mock.patch.object(af, "prompt_launch_selection") as prompt, mock.patch.object(af, "launch_tmux", return_value=0) as tmux:
            self.run_main(self.main_args(self.manifest(), "--job", "job-2"))
        prompt.assert_not_called()
        self.assertEqual(tmux.call_args.kwargs["job_id"], "job-2")
        self.assertIsNone(tmux.call_args.kwargs.get("job_ids"))

    # ollama

    def test_ollama_endpoint_follows_the_shared_cases(self) -> None:
        # The Windows tests read the same file, so the two platforms cannot drift apart.
        cases_path = Path(__file__).resolve().parent.parent / "tests" / "ollama-host-cases.json"
        cases = json.loads(cases_path.read_text(encoding="utf-8"))["cases"]
        self.assertGreater(len(cases), 40)
        for case in cases:
            if "in_repeat" in case:
                rep = case["in_repeat"]
                value = rep["prefix"] + rep["char"] * rep["count"] + rep["suffix"]
            else:
                value = case["in"]
            label = repr(value)[:80]
            endpoint = af.ollama_endpoint(value)
            if "error" in case:
                self.assertEqual(endpoint["Port"], 0, label)
                manifest = {"OllamaEnv": {"OLLAMA_HOST": value}}
                state = af.ollama_state(manifest, True)
                self.assertEqual(state["State"], "unavailable", label)
                self.assertIn(case["error"], state["Message"], label)
                self.assertEqual((state["Host"], state["Listening"]), (endpoint["Display"], None), label)
            else:
                self.assertEqual((endpoint["Host"], endpoint["Port"]), (case["host"], case["port"]), label)
        # a port with thousands of digits does not break the status of a person who never selected ollama
        with mock.patch.dict(os.environ, {"OLLAMA_HOST": "h:" + "1" * 5000}):
            launch = af.launch_summary(self.manifest(), self.install)
        self.assertEqual(launch["Services"]["Ollama"]["Host"], "h:11434")

    def test_ollama_endpoint_display(self) -> None:
        self.assertEqual(af.ollama_endpoint("[::1]:5000")["Display"], "[::1]:5000")
        self.assertEqual(af.ollama_endpoint("a:b:c")["Display"], "[a:b:c]:11434")
        self.assertEqual(af.ollama_endpoint("myhost:5")["Display"], "myhost:5")
        # a zone is kept for the probe, and only the wildcard test ignores it
        self.assertEqual(af.ollama_endpoint("[fe80::1%eth0]:5")["Host"], "fe80::1%eth0")

    def test_find_ollama_sources_and_validation(self) -> None:
        exe = self.work / "ollama"
        exe.write_text("x\n", encoding="utf-8")
        exe.chmod(0o755)
        found = af.find_ollama({"Ollama": str(exe)})
        self.assertEqual((found["Path"], found["Source"]), (os.path.normpath(str(exe)), "manifest"))
        missing = af.find_ollama({"Ollama": str(self.work / "nope")})
        self.assertIsNone(missing["Path"])
        self.assertIn("nope", missing["Note"])
        with mock.patch.object(af.shutil, "which", return_value=str(exe)):
            self.assertEqual(af.find_ollama({})["Source"], "detected")
            # a bad manifest path never falls back to PATH
            self.assertIsNone(af.find_ollama({"Ollama": str(self.work / "nope")})["Path"])
        with mock.patch.object(af.shutil, "which", return_value=None):
            self.assertIsNone(af.find_ollama({})["Path"])
        for bad in ("relative/ollama", "", 5, str(exe) + '"', str(exe) + "%x", str(exe) + "\u00e9"):
            self.assertIsNone(af.find_ollama({"Ollama": bad})["Path"], repr(bad))
        for bad_env in ({"A=B": "x"}, {"": "x"}, {"A": 1}, ["A"]):
            result = af.find_ollama({"Ollama": str(exe), "OllamaEnv": bad_env})
            self.assertIsNone(result["Path"], repr(bad_env))
            self.assertIn("OllamaEnv", result["Note"])

    def test_tcp_listening(self) -> None:
        with socket.socket() as server:
            server.bind(("127.0.0.1", 0))
            server.listen(64)
            self.assertTrue(af.tcp_listening("127.0.0.1", server.getsockname()[1]))
        self.assertFalse(af.tcp_listening("127.0.0.1", free_port()))

    def test_tcp_listening_finds_a_server_by_a_name_that_resolves_to_several_addresses(self) -> None:
        with socket.socket() as server:
            server.bind(("127.0.0.1", 0))
            server.listen(64)
            port = server.getsockname()[1]
            # the IPv6 address comes first, as some resolvers order them, and nothing listens on it
            infos = [
                (socket.AF_INET6, socket.SOCK_STREAM, 6, "", ("::1", port, 0, 0)),
                (socket.AF_INET, socket.SOCK_STREAM, 6, "", ("127.0.0.1", port)),
            ]
            with mock.patch.object(af.socket, "getaddrinfo", return_value=infos):
                self.assertTrue(af.tcp_listening("somehost", port))
            with mock.patch.object(af.socket, "getaddrinfo", side_effect=socket.gaierror("no name")):
                self.assertFalse(af.tcp_listening("somehost", port))

    def test_tcp_listening_resolves_localhost(self) -> None:
        try:
            names = {info[4][0] for info in socket.getaddrinfo("localhost", None, socket.AF_INET)}
        except OSError:
            names = set()
        if "127.0.0.1" not in names:
            self.skipTest("localhost does not resolve to 127.0.0.1 on this machine")
        with socket.socket() as server:
            server.bind(("127.0.0.1", 0))
            server.listen(64)
            self.assertTrue(af.tcp_listening("localhost", server.getsockname()[1]))

    def test_tcp_listening_bounds_the_name_lookup(self) -> None:
        release = threading.Event()
        self.addCleanup(release.set)

        def slow(*args: object, **kwargs: object) -> list:
            release.wait(5)
            raise socket.gaierror("too late")

        started = time.monotonic()
        with mock.patch.object(af.socket, "getaddrinfo", side_effect=slow):
            self.assertFalse(af.tcp_listening("slow.invalid", 11434, timeout=0.2))
        self.assertLess(time.monotonic() - started, 2.0)

    def test_start_ollama_already_listening_does_not_spawn(self) -> None:
        with socket.socket() as server:
            server.bind(("127.0.0.1", 0))
            server.listen(64)
            port = server.getsockname()[1]
            manifest = {"OllamaEnv": {"OLLAMA_HOST": f"127.0.0.1:{port}"}}  # no binary at all
            popen = mock.Mock()
            result = af.start_ollama_server(manifest, self.work / "state", popen=popen)
            popen.assert_not_called()
            self.assertEqual((result["State"], result["Host"], result["Selected"], result["Pid"]), ("already-running", f"127.0.0.1:{port}", True, None))
            self.assertEqual(af.ollama_state(manifest, True)["State"], "already-running")
            with mock.patch.object(af, "tcp_listening") as probe:
                disabled = af.ollama_state(manifest, False)
            probe.assert_not_called()
            self.assertEqual((disabled["State"], disabled["Listening"], disabled["Selected"]), ("disabled", None, False))

    def test_start_ollama_missing_binary_is_unavailable(self) -> None:
        port = free_port()
        manifest = {"Ollama": str(self.work / "missing"), "OllamaEnv": {"OLLAMA_HOST": f"127.0.0.1:{port}"}}
        popen = mock.Mock()
        result = af.start_ollama_server(manifest, self.work / "state", popen=popen)
        popen.assert_not_called()
        self.assertEqual(result["State"], "unavailable")
        self.assertIn("missing", result["Message"])
        self.assertIsNone(result["Executable"])
        state = af.ollama_state(manifest, True)
        self.assertEqual((state["State"], state["Listening"], state["Pid"]), ("unavailable", False, None))
        self.assertEqual(af.ollama_state(manifest, False)["State"], "disabled")

    def test_start_ollama_with_stub_server_starts_once(self) -> None:
        port = free_port()
        manifest, popen, record = self.ollama_stub(port)
        state_dir = self.work / "state"
        self.assertEqual(af.ollama_state(manifest, True)["State"], "not-running")
        first = af.start_ollama_server(manifest, state_dir, ready_timeout=20.0, popen=popen)
        self.assertEqual(first["State"], "started", first)
        self.assertEqual(first["Host"], f"127.0.0.1:{port}")
        self.assertEqual(first["Pid"], self.procs[0].pid)
        self.assertTrue((state_dir / "ollama-serve.log").is_file())
        self.assertEqual(af.ollama_state(manifest, True)["State"], "already-running")
        second = af.start_ollama_server(manifest, state_dir, ready_timeout=20.0, popen=popen)
        self.assertEqual(second["State"], "already-running")
        self.assertEqual(len(self.procs), 1)
        self.assertEqual(len(record.read_text(encoding="utf-8").split()), 1)

    def test_start_ollama_reports_exit_and_slow_start_and_spawn_errors(self) -> None:
        port = free_port()
        manifest, _, _ = self.ollama_stub(port)
        state_dir = self.work / "state"

        def exiting(cmd, **kwargs):
            proc = subprocess.Popen([sys.executable, "-c", "import sys; sys.exit(3)"], **kwargs)
            self.procs.append(proc)
            return proc

        result = af.start_ollama_server(manifest, state_dir, ready_timeout=20.0, popen=exiting)
        self.assertEqual(result["State"], "unavailable")
        self.assertIn("code 3", result["Message"])

        def idle(cmd, **kwargs):
            proc = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"], **kwargs)
            self.procs.append(proc)
            return proc

        result = af.start_ollama_server(manifest, state_dir, ready_timeout=0.3, popen=idle)
        self.assertEqual(result["State"], "started")
        self.assertIn("not listening", result["Message"])

        def failing(cmd, **kwargs):
            raise OSError("cannot spawn")

        result = af.start_ollama_server(manifest, state_dir, popen=failing)
        self.assertEqual(result["State"], "unavailable")
        self.assertIn("cannot spawn", result["Message"])

    def test_port_zero_is_unavailable_and_never_started(self) -> None:
        manifest = {"Ollama": str(self.cli), "OllamaEnv": {"OLLAMA_HOST": "127.0.0.1:0"}}
        popen = mock.Mock()
        with mock.patch.object(af, "tcp_listening") as probe:
            state = af.ollama_state(manifest, True)
            started = af.start_ollama_server(manifest, self.work / "state", popen=popen)
            disabled = af.ollama_state(manifest, False)
        probe.assert_not_called()
        popen.assert_not_called()
        for result in (state, started):
            self.assertEqual(result["State"], "unavailable")
            self.assertIn("port 0", result["Message"])
            self.assertIn("does not start one", result["Message"])
        self.assertIsNone(state["Listening"])
        self.assertEqual(disabled["State"], "disabled")

    def test_start_ollama_replaces_the_log_of_the_previous_start(self) -> None:
        manifest = {"Ollama": str(self.cli), "OllamaEnv": {"OLLAMA_HOST": f"127.0.0.1:{free_port()}"}}
        state_dir = self.work / "state"
        state_dir.mkdir()
        log = state_dir / "ollama-serve.log"
        log.write_text("old run\n", encoding="utf-8")

        def popen(cmd, stdout, **kwargs):
            if os.name != "nt":
                import fcntl
                # a server from an earlier start that still writes lands at the end, not past a hole
                self.assertTrue(fcntl.fcntl(stdout.fileno(), fcntl.F_GETFL) & os.O_APPEND)
            stdout.write(b"new run\n")
            return mock.Mock(pid=1, poll=mock.Mock(return_value=3))

        result = af.start_ollama_server(manifest, state_dir, popen=popen)
        self.assertEqual(result["State"], "unavailable")
        self.assertEqual(log.read_text(encoding="utf-8"), "new run\n")

    def test_invalid_launch_preferences_are_named_in_the_summary_and_the_status_text(self) -> None:
        manifest = self.manifest()
        self.assertEqual(af.launch_summary(manifest, self.install)["Problem"], "")
        _, out, _ = self.run_main(self.main_args(manifest, "--status"))
        self.assertNotIn("Launch preferences:", out)
        path = self.prefs_path()
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("{not json", encoding="utf-8")
        launch = af.launch_summary(manifest, self.install)
        self.assertIn("not valid JSON", launch["Problem"])
        self.assertEqual(launch["SelectedJobs"], ["job-1", "job-2", "job-3"])
        code, out, _ = self.run_main(self.main_args(manifest, "--status"))
        self.assertEqual(code, 0)
        self.assertEqual(len([line for line in out.splitlines() if line.startswith("Launch preferences: ")]), 1)
        self.assertIn(f"Launch preferences: {launch['Problem']}", out)
        _, out, _ = self.run_main(self.main_args(manifest, "--status", "--json"))
        self.assertEqual(json.loads(out)["Launch"]["Problem"], launch["Problem"])
        self.assertIn("Launch preferences:", af.format_status_watch(af.status_snapshot(manifest, self.install)))

    # tmux sessions that already run

    def tmux_fake(self, existing: bool, recorded: str | None, calls: list) -> object:
        def fake_run(cmd: list[str], **kwargs: object) -> subprocess.CompletedProcess:
            calls.append(cmd)
            if cmd[:2] == ["tmux", "show-options"]:
                if recorded is None:
                    return subprocess.CompletedProcess(cmd, 1, "", "unknown option")
                return subprocess.CompletedProcess(cmd, 0, recorded + "\n", "")
            return subprocess.CompletedProcess(cmd, 0)

        return fake_run

    def run_launch_tmux(self, existing: bool, recorded: str | None, before_attach: object = None, tty: bool = False, layout: str = "") -> tuple:
        calls: list = []
        plan = {"Sessions": [{"SessionName": "fleet-a", "TmuxCommands": [["new-session", "-d", "-s", "fleet-a"]], "Jobs": [{"Id": "job-1"}, {"Id": "job-3"}]}]}
        if layout:
            plan["Layout"] = layout
        class Terminal(io.StringIO):
            def isatty(self) -> bool:
                return tty

        out = Terminal()
        with mock.patch.object(af.shutil, "which", return_value="/usr/bin/tmux"), \
                mock.patch.object(af, "build_launch_plan", return_value=plan), \
                mock.patch.object(af, "tmux_has_session", return_value=existing), \
                mock.patch.object(af.subprocess, "run", side_effect=self.tmux_fake(existing, recorded, calls)), \
                mock.patch.dict(af.os.environ, {"TMUX": ""}), \
                contextlib.redirect_stdout(out):
            code = af.launch_tmux(self.manifest(), self.install, before_attach=before_attach)
        self.assertEqual(code, 0)
        return calls, out.getvalue()

    def test_a_new_session_records_its_jobs(self) -> None:
        calls, out = self.run_launch_tmux(False, None)
        self.assertEqual(calls, [["tmux", "new-session", "-d", "-s", "fleet-a"], ["tmux", "set-option", "-t", "=fleet-a", "@agent_fleet_jobs", "job-1,job-3"]])
        self.assertNotIn("already running", out)

    def test_a_running_session_without_a_selected_job_says_how_to_open_it(self) -> None:
        calls, out = self.run_launch_tmux(True, "job-1")
        self.assertIn("tmux session fleet-a is already running without job-3. Close it (tmux kill-session -t fleet-a) and run agent-fleet again to open them.", out)
        self.assertFalse([c for c in calls if c[1] in ("new-session", "set-option")])
        _, out = self.run_launch_tmux(True, "job-3,job-1")
        self.assertNotIn("already running without", out)
        # a session that cannot be inspected is not guessed about
        _, out = self.run_launch_tmux(True, None)
        self.assertNotIn("already running without", out)

    def test_an_unavailable_ollama_shows_inside_tmux_when_attaching(self) -> None:
        calls, _ = self.run_launch_tmux(True, "job-1,job-3", before_attach=lambda: "ollama serve unavailable: no #1", tty=True)
        attach = calls[-1]
        self.assertEqual(attach[:4], ["tmux", "attach-session", "-t", "=fleet-a"])
        self.assertEqual(attach[4:], [";", "display-message", "-d", "10000", "ollama serve unavailable: no ##1"])
        calls, _ = self.run_launch_tmux(True, "job-1,job-3", before_attach=lambda: None, tty=True)
        self.assertEqual(calls[-1], ["tmux", "attach-session", "-t", "=fleet-a"])
        # a tmux that rejects the notice still attaches
        outcomes = [subprocess.CompletedProcess([], 1), subprocess.CompletedProcess([], 0)]
        with mock.patch.object(af.subprocess, "run", side_effect=outcomes) as run, \
                mock.patch.object(af, "tmux_has_session", return_value=True):
            af.tmux_attach("attach-session", "fleet-a", "note")
        self.assertEqual(run.call_args_list[1].args[0], ["tmux", "attach-session", "-t", "=fleet-a"])
        # an attach that worked and then lost its server does not attach again
        with mock.patch.object(af.subprocess, "run", return_value=subprocess.CompletedProcess([], 1)) as run, \
                mock.patch.object(af, "tmux_has_session", return_value=False):
            af.tmux_attach("attach-session", "fleet-a", "note")
        self.assertEqual(run.call_count, 1)

    def test_a_missing_job_shows_inside_tmux_when_attaching(self) -> None:
        calls, out = self.run_launch_tmux(True, "job-1", before_attach=lambda: "ollama serve unavailable: x", tty=True)
        line = "tmux session fleet-a is already running without job-3. Close it (tmux kill-session -t fleet-a) and run agent-fleet again to open them."
        self.assertIn(line, out)
        self.assertEqual(calls[-1][4:], [";", "display-message", "-d", "10000", f"{line} ollama serve unavailable: x"])

    def test_ollama_host_falls_back_to_the_environment(self) -> None:
        with mock.patch.dict(os.environ, {"OLLAMA_HOST": "envhost:1234"}):
            self.assertEqual(af.ollama_state({}, False)["Host"], "envhost:1234")
            self.assertEqual(af.ollama_state({"OllamaEnv": {"OLLAMA_HOST": "other:99"}}, False)["Host"], "other:99")
        with mock.patch.dict(os.environ):
            os.environ.pop("OLLAMA_HOST", None)
            self.assertEqual(af.ollama_state({}, False)["Host"], "127.0.0.1:11434")

    # review batch: launch order, errors and tmux names

    def full_launch_manifest(self) -> dict:
        manifest = self.manifest()
        manifest["Ollama"] = str(self.cli)
        manifest["OllamaEnv"] = {"OLLAMA_HOST": "127.0.0.1:1"}
        self.save_prefs({"job-1": True, "job-2": True, "job-3": True}, ollama=True, dont_ask=True)
        return manifest

    def test_full_launch_probes_ollama_only_after_the_sessions(self) -> None:
        manifest = self.full_launch_manifest()
        log: list = []

        def fake_tmux(*args: object, **kwargs: object) -> int:
            log.append("sessions")
            kwargs["before_attach"]()
            return 0

        def probe(host: str, port: int, timeout: float = 0.5) -> bool:
            log.append("probe")
            return True

        with mock.patch.object(af, "tcp_listening", probe), mock.patch.object(af, "launch_tmux", fake_tmux):
            code, out, _ = self.run_main(self.main_args(manifest))
        self.assertEqual(code, 0)
        self.assertEqual(log, ["sessions", "probe"])
        self.assertIn("ollama serve: already-running", out)
        # print-plan and status still check the endpoint
        with mock.patch.object(af, "tcp_listening", probe):
            log.clear()
            self.run_main(self.main_args(manifest, "--print-plan"))
        self.assertEqual(log, ["probe"])

    def test_a_broken_ollama_env_does_not_fall_back_to_the_shell_address(self) -> None:
        popen = mock.Mock()
        for bad in ({"OLLAMA_HOST": "127.0.0.1:1", "OLLAMA_MODELS": 5}, {" ": "x"}, {"\t": "x"}):
            manifest = {"Ollama": str(self.cli), "OllamaEnv": bad}
            with mock.patch.dict(os.environ, {"OLLAMA_HOST": "127.0.0.1:2"}), mock.patch.object(af, "tcp_listening", return_value=True) as probe:
                selected = af.ollama_state(manifest, True)
                disabled = af.ollama_state(manifest, False)
                started = af.start_ollama_server(manifest, self.work / "state", popen=popen)
            probe.assert_not_called()
            popen.assert_not_called()
            for result, state in ((selected, "unavailable"), (disabled, "disabled"), (started, "unavailable")):
                self.assertEqual(result["State"], state, repr(bad))
                self.assertIn("OllamaEnv", result["Message"])
                self.assertIsNone(result["Host"])
                self.assertEqual(result["Executable"], os.path.normpath(str(self.cli)))
            self.assertIsNone(selected["Listening"])
            self.assertIsNone(disabled["Listening"])

    def test_a_failing_job_does_not_stop_the_ollama_start(self) -> None:
        manifest = self.full_launch_manifest()
        real_run = subprocess.run

        def fake_run(cmd: list, **kwargs: object) -> subprocess.CompletedProcess:
            if cmd[0] != "tmux":
                return real_run(cmd, **kwargs)
            if cmd[1] == "new-session":
                raise subprocess.CalledProcessError(1, cmd)
            return subprocess.CompletedProcess(cmd, 1, "", "")

        started = {"State": "started", "Host": "127.0.0.1:1", "Message": ""}
        with mock.patch.object(af.shutil, "which", return_value="/usr/bin/tmux"), \
                mock.patch.object(af.subprocess, "run", side_effect=fake_run), \
                mock.patch.object(af, "start_ollama_server", return_value=started) as start:
            with self.assertRaises(subprocess.CalledProcessError):
                self.run_main(self.main_args(manifest))
        start.assert_called_once()
        # a launch that fails after it called before_attach does not start the service twice
        def late_failure(*args: object, **kwargs: object) -> int:
            kwargs["before_attach"]()
            raise subprocess.CalledProcessError(1, ["tmux", "attach-session"])

        with mock.patch.object(af, "launch_tmux", side_effect=late_failure), \
                mock.patch.object(af, "start_ollama_server", return_value=started) as start:
            with self.assertRaises(subprocess.CalledProcessError):
                self.run_main(self.main_args(manifest))
        start.assert_called_once()

    def test_a_choice_that_cannot_be_saved_is_one_line_and_starts_nothing(self) -> None:
        choice = {"Jobs": {"job-1": True, "job-2": True, "job-3": True}, "Ollama": True, "DontAskAgain": False}
        manifest = self.manifest()
        manifest["Ollama"] = str(self.cli)
        with mock.patch.object(af, "is_interactive_session", return_value=True), \
                mock.patch.object(af, "prompt_launch_selection", return_value=choice), \
                mock.patch.object(af, "write_launch_preferences", side_effect=PermissionError(13, "denied")), \
                mock.patch.object(af, "launch_tmux") as tmux, mock.patch.object(af, "start_ollama_server") as ollama:
            code, out, err = self.run_main(self.main_args(manifest))
        self.assertNotEqual(code, 0)
        self.assertEqual(len(err.strip().splitlines()), 1)
        self.assertTrue(err.startswith("could not save your launch choice: "), err)
        self.assertIn("denied", err)
        self.assertNotIn("Traceback", err + out)
        tmux.assert_not_called()
        ollama.assert_not_called()

    def test_status_watch_shows_the_launch_selection(self) -> None:
        self.save_prefs({"job-1": True, "job-2": False, "job-3": True})
        snap = af.status_snapshot(self.manifest(), self.install)
        watch = af.format_status_watch(snap)
        self.assertIn("Launch selection (saved): job-1, job-3; skipped: job-2", watch)
        self.assertIn(af.format_launch_line(snap["Launch"]), watch)

    def test_tmux_targets_name_the_session_exactly(self) -> None:
        calls: list = []

        def fake_run(cmd: list, **kwargs: object) -> subprocess.CompletedProcess:
            calls.append(cmd)
            return subprocess.CompletedProcess(cmd, 0, "job-1\n", "")

        with mock.patch.object(af.subprocess, "run", side_effect=fake_run):
            af.tmux_has_session("fleet-a")
            af.tmux_session_jobs("fleet-a")
            af.tmux_attach("attach-session", "fleet-a")
            af.tmux_attach("switch-client", "fleet-a", "note")
        launched, _ = self.run_launch_tmux(False, None, tty=True)
        calls.extend(launched)
        named = [c for c in calls if c[1] in ("has-session", "show-options", "set-option", "attach-session", "switch-client")]
        self.assertEqual(len(named), 6)
        for command in named:
            self.assertEqual(command[command.index("-t") + 1], "=fleet-a", command)

    def test_status_does_not_report_a_job_that_the_running_session_does_not_hold(self) -> None:
        manifest = self.manifest()
        states = lambda: [row["Session"]["State"] for row in af.status_snapshot(manifest, self.install)["Jobs"]]
        with mock.patch.object(af.shutil, "which", return_value="/usr/bin/tmux"), mock.patch.object(af, "tmux_has_session", return_value=True):
            with mock.patch.object(af, "tmux_session_jobs", return_value=["job-1", "job-3"]):
                self.assertEqual(states(), ["observed", "absent", "observed"])
            # a session of an older Fleet records nothing, so its existence is all that is known
            with mock.patch.object(af, "tmux_session_jobs", return_value=None):
                self.assertEqual(states(), ["observed"] * 3)
            # a JobWindows session is named after its job
            manifest["JobsLayout"] = "JobWindows"
            with mock.patch.object(af, "tmux_session_jobs", return_value=["job-1"]):
                self.assertEqual(states(), ["observed"] * 3)
        with mock.patch.object(af.shutil, "which", return_value="/usr/bin/tmux"), mock.patch.object(af, "tmux_has_session", return_value=False):
            self.assertEqual(states(), ["absent"] * 3)

    def test_prompt_treats_only_ascii_digits_as_numbers(self) -> None:
        result, shown = self.prompt(["\u00b2 \u00b3", "9" * 5000, "", ""])
        self.assertIn("Unknown entry '\u00b2'", shown)
        self.assertIn("Unknown entry '\u00b3'", shown)
        self.assertEqual(shown.count("Unknown entry"), 3)
        self.assertEqual(result["Jobs"], {"job-1": True, "job-2": True})

    def test_a_jobs_value_that_is_not_a_list_gets_the_manifest_error(self) -> None:
        for bad in (None, 5, {"Id": "job-1"}, "job-1"):
            manifest = self.manifest()
            manifest["Jobs"] = bad
            message = "Configure 1 to 16 Jobs entries."
            with self.assertRaisesRegex(ValueError, message):
                af.launch_summary(manifest, self.install)
            with self.assertRaisesRegex(ValueError, message):
                af.status_snapshot(manifest, self.install)
            with self.assertRaisesRegex(ValueError, message):
                af.run_launch_selection(manifest, self.install, interactive=True, selector=mock.Mock())
            for flag in ("--print-plan", "--status"):
                with self.assertRaisesRegex(ValueError, message):
                    self.run_main(self.main_args(manifest, flag))

    def test_a_remembered_choice_that_selects_nothing_is_not_remembered(self) -> None:
        # job-1 was the only selected job, and it left the manifest
        self.save_prefs({"gone": True, "job-1": False, "job-2": False, "job-3": False}, dont_ask=True)
        seen: list = []
        choice = {"Jobs": {"job-2": True}, "Ollama": False, "DontAskAgain": True}
        outcome = af.run_launch_selection(self.manifest(), self.install, interactive=True, selector=lambda model: seen.append(model) or choice)
        self.assertEqual(outcome["Reason"], "selected")
        self.assertFalse(seen[0]["DontAskAgain"])
        self.assertEqual([j["Checked"] for j in seen[0]["Jobs"]], [False, False, False])
        # without a terminal nothing launches, and the line names the way to choose
        self.save_prefs({"gone": True, "job-1": False, "job-2": False, "job-3": False}, dont_ask=True)
        with mock.patch.object(af, "is_interactive_session", return_value=False), mock.patch.object(af, "launch_tmux") as tmux:
            code, out, _ = self.run_main(self.main_args(self.manifest()))
        self.assertEqual(code, 0)
        tmux.assert_not_called()
        self.assertIn("agent-fleet --select", out)
        # a remembered ollama is a service, so that choice stands
        self.save_prefs({"job-1": False, "job-2": False, "job-3": False}, ollama=True, dont_ask=True)
        selector = mock.Mock()
        outcome = af.run_launch_selection(self.manifest(), self.install, interactive=True, selector=selector)
        self.assertEqual(outcome["Reason"], "remembered")
        selector.assert_not_called()

    def test_a_session_of_an_older_fleet_says_that_its_jobs_cannot_be_told(self) -> None:
        line = (
            "tmux session fleet-a was started by an older Fleet, so Fleet cannot tell which selected jobs it holds. "
            "Close it (tmux kill-session -t fleet-a) and run agent-fleet again to open them."
        )
        calls, out = self.run_launch_tmux(True, None, before_attach=lambda: "note", tty=True)
        self.assertIn(line, out)
        self.assertNotIn("already running without", out)
        self.assertEqual(calls[-1][4:], [";", "display-message", "-d", "10000", f"{line} note"])
        # a JobWindows session holds the one job that its name says
        _, out = self.run_launch_tmux(True, None, layout="JobWindows")
        self.assertNotIn("older Fleet", out)
        # a session that records its jobs is not an older Fleet
        _, out = self.run_launch_tmux(True, "job-1,job-3")
        self.assertNotIn("older Fleet", out)


if __name__ == "__main__":
    unittest.main()
