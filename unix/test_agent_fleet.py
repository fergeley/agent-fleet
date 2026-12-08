#!/usr/bin/env python3
"""Unit tests for the macOS/Linux (tmux) Agent Fleet 2.1.0 backend."""

from __future__ import annotations

import contextlib
import gc
import io
import json
import os
import re
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import warnings
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import agent_fleet as af

SHARED_TESTS = Path(__file__).resolve().parent.parent / "tests"
FLEET_MESSAGES = json.loads((SHARED_TESTS / "fleet-messages.json").read_text(encoding="utf-8"))


def fleet_message(key: str, **items: object) -> str:
    """The text of tests/fleet-messages.json with the unix platform values, then the item values, substituted."""
    text = FLEET_MESSAGES["messages"][key]
    for name, value in FLEET_MESSAGES["platform"]["unix"].items():
        text = text.replace("{" + name + "}", value)
    missing = set(re.findall(r"\{(\w+)\}", text)) - set(items)
    assert not missing, (key, missing)
    for name, value in items.items():
        text = text.replace("{" + name + "}", str(value))
    return text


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

    def test_tab_colors_that_end_with_a_newline_are_refused(self) -> None:
        # P7-1: $ also matches before a final newline, so these once passed.
        for colors, message in (({"hub": "#40a02b\n"}, "RRGGBB"), ({"hub\n": "#40a02b"}, "tab name is invalid")):
            with self.subTest(colors=colors):
                manifest = self.base_manifest()
                manifest["TabColors"] = colors
                with self.assertRaisesRegex(ValueError, message):
                    af.validate_manifest(manifest)

    def test_rejects_git_dir_in_job_env(self) -> None:
        bad = self.base_manifest()
        bad["Jobs"][0]["Env"] = {"GIT_DIR": "/tmp/other"}
        with self.assertRaisesRegex(ValueError, "Git source"):
            af.validate_manifest(bad)

    def test_rejects_an_equals_sign_in_a_job_env_key(self) -> None:
        # With an empty value the key reaches `env -u`, which fails on a name with '='.
        for value in ("", "x"):
            with self.subTest(value=value):
                bad = self.base_manifest()
                bad["Jobs"][0]["Env"] = {"A=B": value}
                with self.assertRaisesRegex(ValueError, "cannot contain '='"):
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
            # Claude reads a leading - in its last argument as an option, so the prompt is refused before it runs.
            mock_run.reset_mock()
            for prompt in ("-p fix it", "  --help"):
                with self.subTest(prompt=prompt):
                    with self.assertRaisesRegex(ValueError, "cannot start with -"):
                        af.dispatch_task(m, self.root / "install", "Claude", str(self.wt2), prompt)
            mock_run.assert_not_called()

        watch_out = af.format_status_watch(af.status_snapshot(m, self.root / "install", profile="work"))
        self.assertIn("profile: work", watch_out)
        self.assertIn("job-1", watch_out)

    def test_a_claude_prompt_is_trimmed_by_the_white_space_of_windows_before_the_dash_check(self) -> None:
        # Pass 21: lstrip() removed U+001C to U+001F, so "<U+001C>-p" was refused here. Windows TrimStart keeps it, and the
        # prompt then starts with a character that is not a dash, so Claude reads no option.
        m = self.base_manifest()
        with mock.patch("subprocess.run") as mock_run:
            mock_run.return_value = mock.Mock(returncode=0, stdout="bg-1\n", stderr="")
            for prompt in (chr(0x1C) + "-p fix it", chr(0x1F) + "--help", chr(0xAD) + "-p fix it"):
                with self.subTest(prompt=ascii(prompt)):
                    res = af.dispatch_task(m, self.root / "install", "Claude", str(self.wt2), prompt)
                    self.assertEqual(res["Result"], "dispatched")
                    self.assertEqual(mock_run.call_args.args[0][-1], prompt)
            mock_run.reset_mock()
            for prompt in (chr(0xA0) + "-p fix it", chr(0x3000) + chr(0x2003) + "--help"):
                with self.subTest(prompt=ascii(prompt)):
                    with self.assertRaisesRegex(ValueError, "cannot start with -"):
                        af.dispatch_task(m, self.root / "install", "Claude", str(self.wt2), prompt)
            mock_run.assert_not_called()

    # Pass 21, second batch: text that Windows trims and compares, and that Python read another way.

    def test_a_git_source_variable_is_matched_by_ascii_case_only(self) -> None:
        # Windows compares the name by OrdinalIgnoreCase. str.upper() turned U+0131 into I and U+017F into S, so a name that is not
        # a Git variable was refused here and accepted on Windows.
        for name in ("git_dir", "Git_Work_Tree", "GIT_INDEX_FILE"):
            with self.subTest(name=name):
                with self.assertRaisesRegex(ValueError, "cannot override Git source variables"):
                    af.parse_job_env({"Env": {name: "x"}}, "job-1")
        for name in ("g" + chr(0x131) + "t_dir", "GIT_ALTERNATE_OBJECT_DIRECTORIE" + chr(0x17F), "GIT_DIR" + chr(0xAD)):
            with self.subTest(name=ascii(name)):
                self.assertEqual(af.parse_job_env({"Env": {name: "x"}}, "job-1"), {name: "x"})

    def test_a_dispatch_is_blank_by_the_white_space_of_windows(self) -> None:
        # strip(), truthiness and a plain test of the prompt took U+001C to U+001F as white space, and a model or a name of white
        # space as a value. Windows IsNullOrWhiteSpace keeps the first and drops the second.
        m = self.base_manifest()
        install = self.root / "install"
        with mock.patch("subprocess.run") as mock_run:
            mock_run.return_value = mock.Mock(returncode=0, stdout="bg-1" + chr(10), stderr="")
            self.assertEqual(af.dispatch_task(m, install, "Claude", str(self.wt2), chr(0x1C))["Result"], "dispatched")
            for blank in (" ", chr(0xA0), chr(0x3000)):
                with self.subTest(blank=hex(ord(blank))):
                    with self.assertRaisesRegex(ValueError, "non-empty --prompt"):
                        af.dispatch_task(m, install, "Claude", str(self.wt2), blank)
                    af.dispatch_task(m, install, "Claude", str(self.wt2), "fix", model=blank, name=blank)
                    self.assertEqual(mock_run.call_args.args[0], [str(self.cli), "--bg", "fix"])
            af.dispatch_task(m, install, "Claude", str(self.wt2), "fix", model=chr(0x1C), name=chr(0x1D))
            self.assertEqual(mock_run.call_args.args[0], [str(self.cli), "--bg", "--model", chr(0x1C), "--name", chr(0x1D), "fix"])
            self.assertEqual(af.queue_message(m, chr(0x1C), chr(0x1F))["Result"], "queued")
            for blank in (" ", chr(0xA0)):
                with self.assertRaisesRegex(ValueError, "Queue requires"):
                    af.queue_message(m, "thread", blank)
        seen: dict = {}

        def fake_popen(cmd, **kwargs):
            seen["cmd"] = list(cmd)
            return mock.Mock(pid=1)

        with mock.patch.object(af.subprocess, "Popen", side_effect=fake_popen):
            af.dispatch_task(m, install, "Codex", str(self.wt2), "fix", model=chr(0x3000))
            self.assertNotIn("-m", seen["cmd"])
            af.dispatch_task(m, install, "Codex", str(self.wt2), "fix", model=chr(0x1C))
            self.assertIn("-m", seen["cmd"])

    def test_an_open_tab_title_branch_and_base_ref_are_blank_by_the_white_space_of_windows(self) -> None:
        m = self.base_manifest()
        install = self.root / "install"
        install.mkdir(parents=True, exist_ok=True)
        mp = self.root / "manifest.json"
        mp.write_text(json.dumps(m), encoding="utf-8")
        wt_free = self.root / "wt-title"
        af.new_worktree(str(self.repo), str(wt_free), base_ref="HEAD", branch="feat/title")

        def window_name(title: str) -> str:
            plan = af.open_tab(m, install, "Antigravity", directory=str(wt_free), tab_title=title, manifest_path=mp, plan_only=True)
            return plan["TmuxCommand"][plan["TmuxCommand"].index("-n") + 1]

        self.assertEqual(window_name(chr(0x1C)), chr(0x1C))
        self.assertEqual(window_name(chr(0xA0) + "mine" + chr(0x3000)), "mine")
        self.assertEqual(window_name(chr(0x3000)), "Antigravity:wt-title")
        # a branch of white space is no branch: --open-tab then needs a directory, and a new worktree is detached
        with self.assertRaisesRegex(ValueError, "requires either --directory"):
            af.open_tab(m, install, "Antigravity", repository=str(self.repo), branch=chr(0xA0), manifest_path=mp, plan_only=True)
        detached = self.root / "wt-detached"
        created = af.new_worktree(str(self.repo), str(detached), base_ref="HEAD", branch=chr(0x3000))
        self.assertEqual(created["Branch"], "(detached)")
        self.assertNotEqual(subprocess.run(["git", "-C", str(detached), "symbolic-ref", "-q", "HEAD"], capture_output=True).returncode, 0, "HEAD is detached")
        # U+001C is not white space for Windows, so "<U+001C>-x" does not start with a dash and goes to Git as a branch name
        with self.assertRaisesRegex(RuntimeError, "git worktree add failed"):
            af.new_worktree(str(self.repo), str(self.root / "wt-dash"), base_ref="HEAD", branch=chr(0x1C) + "-x")
        adhoc = self.root / "wt-adhoc-blank"
        af.new_worktree(str(self.repo), str(adhoc), base_ref="HEAD", branch="feat/blank-base")
        self.assertEqual(af.clean_worktree(str(adhoc), install, base_ref=chr(0x3000), dry_run=True, manifest_path=mp)["Result"], "dry-run")

    def test_the_lines_of_git_and_of_a_worktreeinclude_split_at_line_breaks_only(self) -> None:
        # PowerShell splits text at line breaks. splitlines() also broke a line at U+001C to U+001E, U+0085 and U+2028.
        line_separator = chr(0x2028)
        with mock.patch.object(af.subprocess, "run", return_value=mock.Mock(returncode=0, stdout="# branch.oid " + "a" * 40 + chr(10) + "# branch.head ma" + line_separator + "in" + chr(10))):
            status = af.git_status(str(self.wt1))
        self.assertEqual((status["Branch"], status["DirtyCount"]), ("ma" + line_separator + "in", 0))
        include_root = Path(tempfile.mkdtemp(dir=self.root))
        (include_root / ".worktreeinclude").write_bytes(("a" + line_separator + "b.txt" + chr(10) + chr(0x1C) + "c.txt" + chr(10)).encode("utf-8"))
        self.assertEqual(af.get_relative_copy_paths(include_root, None, allow_include=True), ["a" + line_separator + "b.txt", chr(0x1C) + "c.txt"])

    @unittest.skipIf(os.name == "nt", "Python on Windows reads the output of git in the code page of the console, so it cannot read U+2028 in a path")
    def test_a_worktree_whose_folder_holds_a_line_separator_is_found_in_the_list_of_worktrees(self) -> None:
        line_separator = chr(0x2028)
        odd = self.root / ("wt" + line_separator + "odd")
        af.new_worktree(str(self.repo), str(odd), base_ref="HEAD", branch="feat/odd")
        install = self.root / "install"
        install.mkdir(parents=True, exist_ok=True)
        mp = self.root / "manifest.json"
        mp.write_text(json.dumps(self.base_manifest()), encoding="utf-8")
        self.assertEqual(af.clean_worktree(str(odd), install, dry_run=True, manifest_path=mp)["Result"], "dry-run")

    def test_a_worktree_copy_path_is_trimmed_by_the_white_space_of_windows(self) -> None:
        self.assertEqual(af._assert_safe_rel_copy_path(chr(0x1C)), chr(0x1C))
        self.assertEqual(af._assert_safe_rel_copy_path(chr(0x1C) + "x.txt" + chr(0xA0)), chr(0x1C) + "x.txt")
        with self.assertRaisesRegex(ValueError, "cannot be empty"):
            af._assert_safe_rel_copy_path(chr(0xA0) + chr(0x3000))

    def test_the_update_commit_and_source_are_trimmed_by_the_white_space_of_windows(self) -> None:
        install = Path(tempfile.mkdtemp(dir=self.root))
        (install / "installation.json").write_text(json.dumps({"ReleaseVersion": "1.0.0"}), encoding="utf-8")
        with mock.patch.object(af, "fetch_text", return_value=json.dumps({"sha": chr(0x1C) + "a" * 40})):
            with self.assertRaisesRegex(RuntimeError, "The Fleet source commit is invalid"):
                af.run_self_update(install, {"UpdateRepo": "owner/repo"})
        self.assertEqual(af.update_source({"UpdateRepo": chr(0xA0) + "owner/repo" + chr(0x3000), "UpdateTransport": chr(0x3000) + "gh"})[:2], ("owner/repo", "gh"))
        with self.assertRaisesRegex(ValueError, "UpdateRepo"):
            af.update_source({"UpdateRepo": chr(0x1C) + "owner/repo"})
        with self.assertRaisesRegex(ValueError, "UpdateTransport"):
            af.update_source({"UpdateTransport": chr(0x1C) + "gh"})

    # Pass 22: blank text, case folding and output text, read as Windows reads them.

    def test_an_open_tab_directory_or_repository_of_white_space_is_not_given(self) -> None:
        m = self.base_manifest()
        install = self.root / "install"
        install.mkdir(parents=True, exist_ok=True)
        mp = self.root / "manifest.json"
        mp.write_text(json.dumps(m), encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "requires either --directory"):
            af.open_tab(m, install, "Antigravity", directory=" ", manifest_path=mp, plan_only=True)
        seen: list = []
        with mock.patch.object(af, "new_worktree", side_effect=lambda repo, *args, **kwargs: seen.append(repo) or {"Result": "created"}), mock.patch.object(af, "load_manifest", return_value=m):
            for blank_text in (" ", chr(0xA0), chr(0x3000)):
                with contextlib.redirect_stdout(io.StringIO()):
                    af.main(["--manifest", str(mp), "--install-root", str(install), "--new-worktree", str(self.root / "wt-main"), "--repository", blank_text])
        self.assertEqual(seen, [os.getcwd()] * 3)

    def test_the_copy_list_removes_duplicates_and_the_tab_folder_is_named_as_windows_does(self) -> None:
        # .NET OrdinalIgnoreCase folds each character to its simple uppercase, but keeps U+0131 and U+017F and the Kelvin sign.
        # str.lower() merged the Kelvin sign with k, and kept the final sigma apart from sigma.
        entries = ["k.txt", chr(0x212A) + ".txt", chr(0x3C3) + ".txt", chr(0x3C2) + ".txt", "I.txt", "i.txt", chr(0x131) + ".txt", "S.txt", chr(0x17F) + ".txt", chr(0x1F80) + ".txt", chr(0x1F88) + ".txt"]
        self.assertEqual(
            af.get_relative_copy_paths(self.repo, {"WorktreeCopyFiles": entries}),
            ["k.txt", chr(0x212A) + ".txt", chr(0x3C3) + ".txt", "I.txt", chr(0x131) + ".txt", "S.txt", chr(0x17F) + ".txt", chr(0x1F80) + ".txt"],
        )
        # the folder name of a new tab: the PowerShell -replace ignores case, so the Kelvin sign stays in it
        m = self.base_manifest()
        install = self.root / "install"
        install.mkdir(parents=True, exist_ok=True)
        mp = self.root / "manifest.json"
        mp.write_text(json.dumps(m), encoding="utf-8")
        plan = af.open_tab(m, install, "Antigravity", repository=str(self.repo), branch="feat/" + chr(0x212A) + chr(0x17F) + "x", manifest_path=mp, plan_only=True)
        self.assertEqual(os.path.basename(plan["Directory"]), "repo-feat-" + chr(0x212A) + "-x")

    def test_a_worktreeinclude_with_a_byte_order_mark_loses_it_as_on_windows(self) -> None:
        include_root = Path(tempfile.mkdtemp(dir=self.root))
        (include_root / ".worktreeinclude").write_bytes(chr(0xFEFF).encode("utf-8") + "a.txt".encode("utf-8") + chr(10).encode("ascii"))
        self.assertEqual(af.get_relative_copy_paths(include_root, None, allow_include=True), ["a.txt"])

    def test_the_output_of_a_client_and_of_git_is_trimmed_by_the_white_space_of_windows(self) -> None:
        # Windows Trim keeps U+001C to U+001F in the output of a client and of git
        m = self.base_manifest()
        install = self.root / "install"
        framed = chr(0x1C) + "bg-1" + chr(0x1D)
        with mock.patch("subprocess.run") as mock_run:
            mock_run.return_value = mock.Mock(returncode=0, stdout=framed + chr(10), stderr="")
            self.assertEqual(af.dispatch_task(m, install, "Claude", str(self.wt2), "fix")["Output"], framed)
            self.assertEqual(af.queue_message(m, "thread", "message")["Output"], framed)
            mock_run.return_value = mock.Mock(returncode=1, stdout=framed, stderr=chr(0x1F) + "failed")
            with self.assertRaisesRegex(RuntimeError, chr(0x1F) + "failed " + chr(0x1C) + "bg-1" + chr(0x1D) + "$"):
                af.dispatch_task(m, install, "Claude", str(self.wt2), "fix")
        with mock.patch.object(af.subprocess, "run", return_value=mock.Mock(returncode=0, stdout="# branch.oid " + chr(0x1C) + "abc" + chr(10) + "# branch.head main" + chr(10))):
            self.assertEqual(af.git_status(str(self.wt1))["Head"], chr(0x1C) + "abc")

    CODEX_PROMPTS = ("--help", "review", "resume", 'say "hi"\nsecond line', "-m other", "r\u00e9sum\u00e9 \u2713")

    def test_a_codex_dispatch_sends_the_prompt_on_standard_input_and_never_in_the_arguments(self) -> None:
        m = self.base_manifest()
        install = self.root / "install"
        for model in ("", "gpt-5"):
            for prompt in self.CODEX_PROMPTS:
                with self.subTest(model=model, prompt=prompt):
                    seen: dict = {}

                    def fake_popen(cmd, **kwargs):
                        seen["cmd"] = list(cmd)
                        seen["stdin_text"] = kwargs["stdin"].read()
                        seen["stdin"] = kwargs["stdin"]
                        return mock.Mock(pid=4321)

                    with mock.patch.object(af.subprocess, "Popen", side_effect=fake_popen):
                        res = af.dispatch_task(m, install, "Codex", str(self.wt2), prompt, model=model)
                    # the same order as Windows: exec -C <dir> --json [-m model] -
                    expected = [str(self.cli), "exec", "-C", str(self.wt2), "--json"] + (["-m", model] if model else []) + ["-"]
                    self.assertEqual(seen["cmd"], expected)
                    self.assertNotIn(prompt, seen["cmd"])
                    self.assertEqual(seen["stdin_text"], prompt.encode("utf-8"))
                    self.assertTrue(seen["stdin"].closed, "the parent keeps no handle of the prompt file")
                    self.assertEqual((res["Result"], res["Pid"]), ("dispatched", 4321))
                    self.assertEqual(Path(res["LogPath"] + ".prompt.txt").read_bytes(), prompt.encode("utf-8"))

    def test_two_codex_dispatches_in_the_same_millisecond_get_their_own_files(self) -> None:
        m = self.base_manifest()
        with mock.patch.object(af.subprocess, "Popen", return_value=mock.Mock(pid=1)), mock.patch.object(af.time, "time", return_value=1700000000.0):
            first = af.dispatch_task(m, self.root / "install", "Codex", str(self.wt2), "first task")
            second = af.dispatch_task(m, self.root / "install", "Codex", str(self.wt2), "second task")
        self.assertNotEqual(first["LogPath"], second["LogPath"])
        self.assertEqual(Path(first["LogPath"] + ".prompt.txt").read_text(encoding="utf-8"), "first task")

    @unittest.skipIf(os.name == "nt", "the stub client is a script that starts through its shebang line")
    def test_a_detached_codex_child_reads_the_prompt_file(self) -> None:
        stub = self.bin_dir / "codex-stub"
        stub.write_text(f"#!{sys.executable}\nimport json, sys\nprint(json.dumps({{'argv': sys.argv[1:], 'stdin': sys.stdin.buffer.read().decode('utf-8')}}))\n", encoding="utf-8")
        stub.chmod(stub.stat().st_mode | stat.S_IXUSR)
        m = self.base_manifest()
        m["Codex"] = str(stub)
        for prompt in self.CODEX_PROMPTS:
            with self.subTest(prompt=prompt):
                with warnings.catch_warnings():
                    # dispatch_task lets go of the Popen object of the detached child, which Python reports when it collects it
                    warnings.simplefilter("ignore", ResourceWarning)
                    res = af.dispatch_task(m, self.root / "install", "Codex", str(self.wt2), prompt)
                    gc.collect()
                os.waitpid(res["Pid"], 0)
                seen = json.loads(Path(res["LogPath"]).read_text(encoding="utf-8"))
                self.assertEqual(seen, {"argv": ["exec", "-C", str(self.wt2), "--json", "-"], "stdin": prompt})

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


class FakeProcess:
    """Stands in for subprocess.Popen. poll() and wait() answer from the arguments, so no test sleeps."""

    def __init__(self, pid: int = 4242, poll_code: int | None = None, wait_code: int | None = None) -> None:
        self.pid = pid
        self.poll_code = poll_code
        self.wait_code = wait_code  # None: wait() raises TimeoutExpired, as a process that keeps running does
        self.wait_timeouts: list = []

    def poll(self) -> int | None:
        return self.poll_code

    def wait(self, timeout: float | None = None) -> int:
        self.wait_timeouts.append(timeout)
        if self.wait_code is None:
            raise subprocess.TimeoutExpired("ollama", timeout)
        return self.wait_code


class FakeClock:
    """The af.time module for a start: sleep moves the clock, so the ready timeout passes at once."""

    def __init__(self) -> None:
        self.now = 0.0

    def monotonic(self) -> float:
        return self.now

    def sleep(self, seconds: float) -> None:
        self.now += seconds


def probe_script(answers: list) -> object:
    """A tcp_listening that gives each answer once and then repeats the last one."""
    feed = list(answers)

    def probe(host: str, port: int, timeout: float = 0.5) -> bool:
        return feed.pop(0) if len(feed) > 1 else feed[0]

    return probe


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
        self.assertRegex(raw["SavedAtUtc"], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{7}Z$")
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
        # P5-4: the outcome carries the choice that was saved, for the launch to apply
        self.assertEqual(outcome, {"Result": "launch", "Prompted": True, "Reason": "selected", "Selection": {"Jobs": {"job-1": True, "job-2": False, "job-3": True}, "Ollama": False, "DontAskAgain": False}})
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

    def test_while_ollama_is_unavailable_the_box_can_only_turn_a_saved_on_off(self) -> None:
        # Owner decision: a saved "on" shows as checked and the person can turn it off, so unchecking saves off. Nothing turns it on.
        jobs = {"job-1": True, "job-2": True, "job-3": True}
        missing = self.manifest()
        missing["Ollama"] = str(self.work / "missing-ollama")

        def run(manifest: dict, answer: bool) -> tuple:
            seen: list = []
            outcome = af.run_launch_selection(manifest, self.install, force_select=True, interactive=True,
                                              selector=lambda model: seen.append(model) or {"Jobs": dict(jobs), "Ollama": answer, "DontAskAgain": True})
            return seen[0]["Ollama"], af.read_launch_preferences(self.prefs_path())["Services"]["Ollama"], outcome["Selection"]["Ollama"]

        # saved on, the person leaves the box as it was: checked, and still saved on
        self.save_prefs(jobs, ollama=True)
        shown, saved, applied = run(missing, True)
        self.assertEqual((shown["Available"], shown["Checked"], saved, applied), (False, True, True, True))
        # saved on, the person unchecks it: saved off
        shown, saved, applied = run(missing, False)
        self.assertEqual((shown["Checked"], saved, applied), (True, False, False))
        # saved off: the box is unchecked, and an answer of on cannot turn it on
        shown, saved, applied = run(missing, True)
        self.assertEqual((shown["Available"], shown["Checked"], saved, applied), (False, False, False, False))
        # a box that can be used follows the answer, in both directions
        found = self.manifest()
        found["Ollama"] = str(self.cli)
        self.assertEqual(run(found, True)[1:], (True, True))
        self.assertEqual(run(found, False)[1:], (False, False))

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
            (True, True, " 0 ", True), (True, True, " FALSE	", True), (True, True, " ", True), (True, True, " true ", False),
            (True, True, "true", False), (True, True, "1", False), (False, True, "", False), (True, False, "", False),
            # Pass 19: strip() removed U+001C to U+001F, which Windows keeps, so these were not a CI run here and were on Windows.
            (True, True, chr(0x1C) + "0", False), (True, True, "false" + chr(0x1D), False), (True, True, chr(0x1F), False),
        ]:
            with mock.patch.object(sys, "stdin", stream(stdin_tty)), mock.patch.object(sys, "stdout", stream(stdout_tty)), mock.patch.dict(os.environ, {"CI": ci}):
                self.assertEqual(af.is_interactive_session(), expected, (stdin_tty, stdout_tty, ci))

    def test_a_job_env_name_is_blank_by_the_white_space_of_windows(self) -> None:
        # Pass 19: strip() removed U+001C, so this name was refused here and accepted on Windows (IsNullOrWhiteSpace keeps it).
        self.assertEqual(af.parse_job_env({"Env": {chr(0x1C): "x"}}, "job-1"), {chr(0x1C): "x"})
        for blank in (" ", "\t", chr(0xA0), chr(0x3000)):
            with self.subTest(blank=hex(ord(blank[0]))):
                with self.assertRaisesRegex(ValueError, "non-empty keys"):
                    af.parse_job_env({"Env": {blank: "x"}}, "job-1")

    def test_a_null_jobs_layout_is_single_window_and_other_values_that_are_not_text_are_refused(self) -> None:
        # Pass 22: manifest.get("JobsLayout", ...) returns None for an explicit null, which was refused. Windows reads null as SingleWindow.
        manifest = self.manifest()
        manifest["JobsLayout"] = None
        self.assertEqual(af.build_launch_plan(manifest, self.install)["Layout"], "SingleWindow")
        sessions = {row["Session"]["Name"] for row in af.status_snapshot(manifest, self.install)["Jobs"]}
        self.assertEqual(sessions, {af.tmux_session_name(self.install, "single")})
        for bad in (False, 0, 5, [], "single"):
            with self.subTest(bad=bad):
                manifest["JobsLayout"] = bad
                with self.assertRaisesRegex(ValueError, "The Jobs layout is invalid"):
                    af.build_launch_plan(manifest, self.install)

    def test_the_update_source_reads_null_false_and_numbers_as_windows_does(self) -> None:
        # Pass 22: str(None) was "None" for the repository, and false or 0 for the transport was https.
        self.assertEqual(af.update_source({"UpdateRepo": None, "UpdateTransport": None, "UpdatePathPrefix": None}), ("fergeley/agent-fleet", "https", ""))
        self.assertEqual(af.update_source({"UpdateRepo": "  ", "UpdateTransport": ""}), ("fergeley/agent-fleet", "https", ""))
        for field in ("UpdateRepo", "UpdateTransport"):
            for bad in (False, True, 0, 5, 1.5):
                with self.subTest(field=field, bad=bad):
                    with self.assertRaisesRegex(ValueError, f"The {field} manifest field is invalid"):
                        af.update_source({field: bad})

    def test_a_plan_of_a_choice_that_selects_no_job_checks_no_job_as_the_launch_does(self) -> None:
        # Pass 22: the launch returns before it checks a job, but --print-plan refused two skipped jobs that share a directory.
        manifest = self.manifest()
        manifest["Jobs"][1]["Directory"] = manifest["Jobs"][0]["Directory"]
        self.save_prefs({"job-1": False, "job-2": False, "job-3": False})
        code, out, err = self.run_main(self.main_args(manifest, "--print-plan"))
        self.assertEqual((code, err), (0, ""))
        plan = json.loads(out)
        self.assertEqual((plan["Sessions"], plan["Launch"]["SelectedJobs"]), ([], []))
        self.assertEqual(af.build_launch_plan(manifest, self.install, job_ids=[])["Sessions"], [])
        # the checks that the launch makes before it reads the selection still apply
        manifest["JobsLayout"] = "Both"
        with self.assertRaisesRegex(ValueError, "The Jobs layout is invalid"):
            af.build_launch_plan(manifest, self.install, job_ids=[])

    def test_go_space_is_the_white_space_of_net_trim(self) -> None:
        # Pass 21: every text that Windows trims is stripped with GO_SPACE here, so the set must stay Python's white space less
        # U+001C to U+001F, which .NET Trim, Char.IsWhiteSpace and Go keep.
        python_space = {c for c in map(chr, range(0x110000)) if c.isspace()}
        self.assertEqual(set(af.GO_SPACE), python_space - set(map(chr, range(0x1C, 0x20))))

    def test_a_job_tab_is_trimmed_by_the_white_space_of_windows(self) -> None:
        # Pass 21: strip() removed U+001C to U+001F, so a tab of them was blank here, and "<U+001C>fleet" was the tab fleet,
        # where Windows keeps them and refuses the name.
        for tab in (chr(0x1C), chr(0x1C) + "fleet", "fleet" + chr(0x1F), " " + chr(0x1D) + " "):
            with self.subTest(tab=ascii(tab)):
                with self.assertRaisesRegex(ValueError, "Tab name is invalid"):
                    af.parse_job_tab({"Tab": tab}, "job-1")
        for blank in (" ", chr(0xA0), chr(0x3000)):
            with self.subTest(blank=hex(ord(blank))):
                with self.assertRaisesRegex(ValueError, "non-empty string"):
                    af.parse_job_tab({"Tab": blank}, "job-1")
        self.assertEqual(af.parse_job_tab({"Tab": chr(0xA0) + " agy " + chr(0x3000)}, "job-1"), "agy")

    def test_the_selector_shows_a_tab_trimmed_by_the_white_space_of_windows(self) -> None:
        # Pass 21: the model and the prompt stripped U+001C to U+001F, which the Windows model and window keep.
        manifest = self.manifest()
        manifest["Jobs"][1]["Tab"] = chr(0x1C)
        manifest["Jobs"][2]["Tab"] = chr(0x1C) + "agy" + chr(0xA0)
        seen: list = []
        af.run_launch_selection(manifest, self.install, interactive=True, selector=lambda model: seen.append(model) or None)
        self.assertEqual([j["Tab"] for j in seen[0]["Jobs"]], ["fleet", chr(0x1C), chr(0x1C) + "agy"])
        _, shown = self.prompt(["q"], seen[0])
        lines = shown.split(chr(10))  # not splitlines(): it also breaks a line at U+001C
        self.assertIn("  2. [x] job-2 (Claude), tab " + chr(0x1C), lines)
        self.assertIn("  3. [x] job-3 (Antigravity), tab " + chr(0x1C) + "agy", lines)

    # prompt_launch_selection

    def model(self, ollama_available: bool = True, ollama_checked: bool = False) -> dict:
        return {
            "Jobs": [
                {"Id": "job-1", "Client": "Codex", "Tab": "fleet", "Checked": True},
                {"Id": "job-2", "Client": "Claude", "Tab": "fleet", "Checked": True},
            ],
            "Ollama": {"Available": ollama_available, "Checked": ollama_checked, "Note": "ollama was not found on PATH."},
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

    def test_prompt_reads_a_number_with_leading_zeros_as_the_same_entry(self) -> None:
        # Pass 16: "01" toggled job 1, but "03" (ollama) and "04" (do not ask again) were unknown entries.
        result, shown = self.prompt(["01 03 004", ""])
        self.assertNotIn("Unknown entry", shown)
        self.assertEqual(result, {"Jobs": {"job-1": False, "job-2": True}, "Ollama": True, "DontAskAgain": True})
        # an unknown entry is repeated as it was typed, not as the number it was read as
        _, shown = self.prompt(["00 0099", "q"])
        self.assertIn("Unknown entry '00'.", shown)
        self.assertIn("Unknown entry '0099'.", shown)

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
        self.assertIn("3. [-] Start headless ollama serve (unavailable: ollama was not found on PATH.)", shown)
        self.assertIn("Ollama cannot be started", shown)

    def test_prompt_shows_a_saved_on_ollama_as_checked_while_unavailable_and_lets_the_person_turn_it_off(self) -> None:
        model = self.model(ollama_available=False, ollama_checked=True)
        # left alone: still on
        result, shown = self.prompt([""], model)
        self.assertTrue(result["Ollama"])
        self.assertIn("3. [x] Start headless ollama serve (unavailable: ollama was not found on PATH.", shown)
        # turned off, and then not back on
        result, shown = self.prompt(["3", "3", ""], model)
        self.assertFalse(result["Ollama"])
        self.assertIn("3. [x] Start headless ollama serve", shown)  # the first screen
        self.assertIn("3. [-] Start headless ollama serve (unavailable: ollama was not found on PATH.)", shown)  # after the first 3
        self.assertIn("Ollama cannot be started", shown)  # the second 3
        # a saved on that cannot start is not something to launch, so with no job checked Enter still asks for one
        result, shown = self.prompt(["1 2", "", "q"], model)
        self.assertIsNone(result)
        self.assertIn("Nothing is selected", shown)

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
        self.assertIn("Launch", single)
        self.assertIsNone(single["Launch"])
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
        cases = [
            (["--status"], "--status"), (["--status", "--json"], "--status"), (["--print-plan"], "--print-plan"),
            (["--job", "job-1"], "--job"), (["--update"], "--update"), (["--open-tab"], "--open-tab"), (["--queue"], "--queue"),
            (["--queue", "--print-plan", "--job", "job-1"], "--print-plan, --job, --queue"),
        ]
        for extra, flags in cases:
            err, out = io.StringIO(), io.StringIO()
            with self.assertRaises(SystemExit) as caught, contextlib.redirect_stderr(err), contextlib.redirect_stdout(out):
                af.main([*manifest_args, "--select", *extra])
            self.assertEqual(caught.exception.code, 2, extra)
            self.assertEqual(err.getvalue(), fleet_message("N7b", flags=flags) + "\n", extra)
            self.assertEqual(out.getvalue(), "", extra)

    def test_main_cancel_returns_zero_without_launching(self) -> None:
        with mock.patch.object(af, "is_interactive_session", return_value=True), \
                mock.patch.object(af, "prompt_launch_selection", return_value=None), \
                mock.patch.object(af, "launch_tmux") as tmux, mock.patch.object(af, "start_ollama_server") as ollama:
            code, out, _ = self.run_main(self.main_args(self.manifest()))
        self.assertEqual((code, out), (0, fleet_message("N1") + "\n"))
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
        self.assertEqual(out, "")  # a started server prints no line
        self.assertEqual(notices, [None])

        # an unavailable ollama is reported on stderr and does not stop the launch
        calls.reset_mock()
        calls.start.return_value = {"State": "unavailable", "Host": "127.0.0.1:1", "Message": "no binary"}
        with mock.patch.object(af, "start_ollama_server", calls.start), mock.patch.object(af, "launch_tmux", calls.tmux):
            code, out, err = self.run_main(self.main_args(manifest))
        self.assertEqual(code, 0)
        notice = fleet_message("N3", Message="no binary")
        self.assertEqual(notice, "Agent Fleet could not start ollama serve. no binary")
        self.assertEqual((out, err), ("", notice + "\n"))
        self.assertEqual(notices[-1], notice)
        calls.tmux.assert_called_once()
        # already running prints no line either
        calls.start.return_value = {"State": "already-running", "Host": "127.0.0.1:1", "Message": ""}
        with mock.patch.object(af, "start_ollama_server", calls.start), mock.patch.object(af, "launch_tmux", calls.tmux):
            code, out, err = self.run_main(self.main_args(manifest))
        self.assertEqual((code, out, err), (0, "", ""))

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
                mock.patch.object(af.sys, "stdin", mock.Mock(isatty=mock.Mock(return_value=True))), \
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
        manifest = self.manifest()
        manifest["Ollama"] = str(self.cli)
        started = {"State": "started", "Host": "127.0.0.1:1", "Message": ""}
        # ollama is selected: it starts as usual and nothing is said
        self.save_prefs({"job-1": False, "job-2": False, "job-3": False}, ollama=True, dont_ask=True)
        with mock.patch.object(af, "launch_tmux") as tmux, mock.patch.object(af, "start_ollama_server", return_value=started) as ollama:
            code, out, err = self.run_main(self.main_args(manifest))
        self.assertEqual((code, out, err), (0, "", ""))
        tmux.assert_not_called()
        ollama.assert_called_once()
        # nothing is selected: one notice, nothing starts, in a session that can ask and in one that cannot
        self.save_prefs({"job-1": False, "job-2": False, "job-3": False}, ollama=False, dont_ask=True)
        nothing = {"Jobs": {"job-1": False, "job-2": False, "job-3": False}, "Ollama": False, "DontAskAgain": False}
        for interactive in (False, True):
            with mock.patch.object(af, "is_interactive_session", return_value=interactive), \
                    mock.patch.object(af, "prompt_launch_selection", return_value=nothing), \
                    mock.patch.object(af, "launch_tmux") as tmux, mock.patch.object(af, "start_ollama_server") as ollama:
                code, out, err = self.run_main(self.main_args(manifest))
            self.assertEqual((code, out), (0, ""), interactive)
            self.assertEqual(err, fleet_message("N2") + "\n", interactive)
            tmux.assert_not_called()
            ollama.assert_not_called()

    def test_main_job_launch_never_prompts(self) -> None:
        with mock.patch.object(af, "is_interactive_session", return_value=True), \
                mock.patch.object(af, "prompt_launch_selection") as prompt, mock.patch.object(af, "launch_tmux", return_value=0) as tmux:
            self.run_main(self.main_args(self.manifest(), "--job", "job-2"))
        prompt.assert_not_called()
        self.assertEqual(tmux.call_args.kwargs["job_id"], "job-2")
        self.assertIsNone(tmux.call_args.kwargs.get("job_ids"))

    # ollama

    def test_ollama_endpoint_follows_the_shared_cases(self) -> None:
        # The Windows tests read the same file, so the two platforms agree on every case in it.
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
        self.assertEqual(missing["Source"], "manifest")
        with mock.patch.object(af.shutil, "which", return_value=str(exe)):
            self.assertEqual(af.find_ollama({})["Source"], "detected")
            # a bad manifest path never falls back to PATH
            self.assertIsNone(af.find_ollama({"Ollama": str(self.work / "nope")})["Path"])
        with mock.patch.object(af.shutil, "which", return_value=None):
            self.assertIsNone(af.find_ollama({})["Path"])
        for bad in ("relative/ollama", "", 5, str(exe) + '"', str(exe) + "%x", str(exe) + "\u00e9"):
            result = af.find_ollama({"Ollama": bad})
            self.assertEqual((result["Path"], result["Source"]), (None, "manifest"), repr(bad))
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
        first = af.start_ollama_server(manifest, state_dir, ready_timeout=20.0, popen=popen, settle=0.2)
        self.assertEqual(first["State"], "started", first)
        self.assertEqual(first["Host"], f"127.0.0.1:{port}")
        self.assertEqual(first["Pid"], self.procs[0].pid)
        self.assertTrue((state_dir / "ollama-serve.log").is_file())
        self.assertEqual(af.ollama_state(manifest, True)["State"], "already-running")
        second = af.start_ollama_server(manifest, state_dir, ready_timeout=20.0, popen=popen, settle=0.2)
        self.assertEqual(second["State"], "already-running")
        self.assertEqual(len(self.procs), 1)
        self.assertEqual(len(record.read_text(encoding="utf-8").split()), 1)

    def test_an_empty_ollama_env_value_removes_the_variable_for_the_server(self) -> None:
        # P7-2: Windows removes a variable that OllamaEnv gives as "", so Unix does the same.
        manifest, _, _ = self.ollama_stub(free_port())
        manifest["OllamaEnv"]["EMPTY_ME"] = ""
        seen: dict = {}

        def exiting(cmd, **kwargs):
            seen.update(kwargs["env"])
            proc = subprocess.Popen([sys.executable, "-c", "import sys; sys.exit(3)"], **kwargs)
            self.procs.append(proc)
            return proc

        with mock.patch.dict(os.environ, {"EMPTY_ME": "from the shell", "KEPT_BY_SHELL": "x"}):
            af.start_ollama_server(manifest, self.work / "state", ready_timeout=20.0, popen=exiting)
        self.assertFalse("EMPTY_ME" in seen, "EMPTY_ME reached the server")  # not assertNotIn: a failure would print the whole environment
        self.assertEqual(seen["KEPT_BY_SHELL"], "x")
        self.assertEqual(seen["OLLAMA_HOST"], manifest["OllamaEnv"]["OLLAMA_HOST"])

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
        self.assertEqual(result["Message"], fleet_message("O7", code=3, addr=f"127.0.0.1:{port}", log=state_dir / "ollama-serve.log"))

        def idle(cmd, **kwargs):
            proc = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"], **kwargs)
            self.procs.append(proc)
            return proc

        result = af.start_ollama_server(manifest, state_dir, ready_timeout=0.3, popen=idle)
        self.assertEqual(result["State"], "started")
        self.assertEqual(result["Message"], fleet_message("O8", seconds=0, addr=f"127.0.0.1:{port}", log=state_dir / "ollama-serve.log"))

        def failing(cmd, **kwargs):
            raise OSError("cannot spawn")

        result = af.start_ollama_server(manifest, state_dir, popen=failing)
        self.assertEqual(result["State"], "unavailable")
        self.assertEqual(result["Message"], fleet_message("O9", error="cannot spawn"))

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
            self.assertEqual(result["Message"], fleet_message("O10", raw="127.0.0.1:0"))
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
        self.assertEqual(launch["Problem"], fleet_message("pref.problem", reason=fleet_message("pref.json"), path=path))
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
            if "-P" in cmd:  # a step that opens a pane prints the IDs of its window and pane
                return subprocess.CompletedProcess(cmd, 0, f"@1 %{len(calls)}\n", "")
            return subprocess.CompletedProcess(cmd, 0)

        return fake_run

    def run_launch_tmux(self, existing: bool, recorded: str | None, before_attach: object = None, tty: bool = False, layout: str = "", code: int = 0) -> tuple:
        calls: list = []
        jobs = af.build_launch_plan(self.manifest(), self.install, job_ids=["job-1", "job-3"])["Sessions"][0]["Jobs"]
        plan = {"Sessions": [{"SessionName": "fleet-a", "TmuxCommands": [["new-session", "-d", "-s", "fleet-a"]], "Jobs": jobs}]}
        if layout:
            plan["Layout"] = layout
        class Terminal(io.StringIO):
            def isatty(self) -> bool:
                return tty

        out = Terminal()
        with mock.patch.object(af.shutil, "which", return_value="/usr/bin/tmux"), \
                mock.patch.object(af.sys, "stdin", Terminal()), \
                mock.patch.object(af, "build_launch_plan", return_value=plan), \
                mock.patch.object(af, "tmux_has_session", return_value=existing), \
                mock.patch.object(af.subprocess, "run", side_effect=self.tmux_fake(existing, recorded, calls)), \
                mock.patch.dict(af.os.environ, {"TMUX": ""}), \
                contextlib.redirect_stdout(out):
            result = af.launch_tmux(self.manifest(), self.install, before_attach=before_attach)
        self.assertEqual(result, code)
        return calls, out.getvalue()

    def test_a_new_session_records_its_jobs(self) -> None:
        calls, out = self.run_launch_tmux(False, None)
        self.assertEqual(calls, [["tmux", "new-session", "-d", "-s", "fleet-a"], ["tmux", "set-option", "-t", "=fleet-a:", "@agent_fleet_jobs", "job-1,job-3"]])
        self.assertNotIn("already running", out)

    def opening_steps(self, calls: list) -> list:
        return [c[1] for c in calls if c[1] in ("new-session", "new-window", "split-window", "select-layout")]

    def run_adding(self, gone: set, recorded: str, sessions: list, tty: bool = False, before_attach: object = None, code: int = 1, manifest: dict | None = None) -> tuple:
        """A launch of job-1 to job-3 that finds the session running with the jobs of recorded, with plan_run as tmux."""
        calls, plan_fake = self.plan_run(gone)

        def fake_run(cmd: list, **kwargs: object) -> subprocess.CompletedProcess:
            if cmd[1] == "show-options":
                calls.append(cmd)
                return subprocess.CompletedProcess(cmd, 0, recorded + "\n", "")
            return plan_fake(cmd, **kwargs)

        class Terminal(io.StringIO):
            def isatty(self) -> bool:
                return tty

        jobs = af.build_launch_plan(self.manifest(), self.install)["Sessions"][0]["Jobs"]
        plan = {"Sessions": [{"SessionName": "fleet-a", "TmuxCommands": [], "Jobs": jobs}]}
        out = Terminal()
        with mock.patch.object(af.shutil, "which", return_value="/usr/bin/tmux"), \
                mock.patch.object(af.sys, "stdin", Terminal()), \
                mock.patch.object(af, "build_launch_plan", return_value=plan), \
                mock.patch.object(af, "tmux_has_session", side_effect=sessions), \
                mock.patch.object(af.subprocess, "run", side_effect=fake_run), \
                mock.patch.dict(af.os.environ, {"TMUX": ""}), \
                contextlib.redirect_stdout(out):
            self.assertEqual(af.launch_tmux(manifest or self.manifest(), self.install, before_attach=before_attach), code)
        return calls, out.getvalue()

    def test_a_running_session_without_a_selected_job_opens_it_in_a_new_window(self) -> None:
        # Pass 12: this said "already running without job-3. Close it ..." and exited 1.
        calls, out = self.run_launch_tmux(True, "job-1")
        self.assertEqual(self.opening_steps(calls), ["new-window"])
        new_window = [c for c in calls if c[1] == "new-window"][0]
        self.assertEqual((new_window[new_window.index("-t") + 1], new_window[new_window.index("-n") + 1]), ("=fleet-a:", "fleet"))
        self.assertEqual(calls[-1], ["tmux", "set-option", "-t", "=fleet-a:", "@agent_fleet_jobs", "job-1,job-3"])
        self.assertEqual(out, "tmux session ready: fleet-a (attach with: tmux attach -t fleet-a)\n")
        # a session that holds every selected job is not changed
        calls, out = self.run_launch_tmux(True, "job-3,job-1")
        self.assertEqual(self.opening_steps(calls), [])
        self.assertFalse([c for c in calls if c[1] == "set-option"])
        # a session that cannot be inspected is not guessed about
        calls, out = self.run_launch_tmux(True, None, code=1)
        self.assertEqual(self.opening_steps(calls), [])
        self.assertNotIn("already running without", out)

    def test_every_missing_job_of_a_tab_opens_in_one_new_window_laid_out_as_in_a_new_session(self) -> None:
        calls, _ = self.run_adding(set(), "job-2", [True], code=0)
        self.assertEqual(self.opening_steps(calls), ["new-window", "split-window", "select-layout"])
        self.assertEqual(calls[-1], ["tmux", "set-option", "-t", "=fleet-a:", "@agent_fleet_jobs", "job-2,job-1,job-3"])
        # held jobs that the selection does not name stay in the record
        manifest = self.manifest()
        manifest["Jobs"].append({"Id": "job-9", "Client": "Codex", "Directory": str(self.worktrees[0])})
        calls, _ = self.run_adding(set(), "job-9", [True], code=0, manifest=manifest)
        self.assertEqual(calls[-1][-1], "job-9,job-1,job-2,job-3")

    def test_a_missing_job_that_does_not_open_is_named_and_the_others_are_recorded(self) -> None:
        # job-2 opens the new window and exits at once, so job-3 cannot split it
        calls, out = self.run_adding({"%1"}, "job-1", [True, True])
        self.assertEqual(out, "job-3 did not open in tmux session fleet-a, because job-2 exited as soon as it started.\ntmux session ready: fleet-a (attach with: tmux attach -t fleet-a)\n")
        self.assertEqual([c for c in calls if c[1] == "set-option"], [["tmux", "set-option", "-t", "=fleet-a:", "@agent_fleet_jobs", "job-1,job-2"]])
        # the line shows inside tmux too, as the notice of an attach
        calls, _ = self.run_adding({"%1"}, "job-1", [True, True], tty=True, before_attach=lambda: "note")
        line = "job-3 did not open in tmux session fleet-a, because job-2 exited as soon as it started."
        self.assertEqual(calls[-1][4:], [";", "display-message", "-d", "10000", "--", f"{line} note"])

    def test_a_session_that_ends_while_jobs_are_added_is_named_and_is_not_attached(self) -> None:
        # the new window cannot be made, and the session is gone
        calls, out = self.run_adding({""}, "job-1", [True, False])
        self.assertEqual(out, "tmux session fleet-a ended before Fleet could add job-2, job-3 to it.\n")
        self.assertFalse([c for c in calls if c[1] in ("set-option", "attach-session")])
        # the session ends before the record is made
        calls, fake_run = self.plan_run(set())

        def run(cmd: list, **kwargs: object) -> subprocess.CompletedProcess:
            if cmd[1] == "show-options":
                return subprocess.CompletedProcess(cmd, 0, "job-1\n", "")
            if cmd[1] == "set-option":
                return subprocess.CompletedProcess(cmd, 1, "", "can't find session")
            return fake_run(cmd, **kwargs)

        jobs = af.build_launch_plan(self.manifest(), self.install)["Sessions"][0]["Jobs"]
        plan = {"Sessions": [{"SessionName": "fleet-a", "TmuxCommands": [], "Jobs": jobs}]}
        out = io.StringIO()
        with mock.patch.object(af.shutil, "which", return_value="/usr/bin/tmux"), \
                mock.patch.object(af, "build_launch_plan", return_value=plan), \
                mock.patch.object(af, "tmux_has_session", side_effect=[True, False]), \
                mock.patch.object(af.subprocess, "run", side_effect=run), \
                contextlib.redirect_stdout(out):
            self.assertEqual(af.launch_tmux(self.manifest(), self.install), 1)
        self.assertEqual(out.getvalue(), "tmux session fleet-a ended before Fleet could add job-2, job-3 to it.\n")

    def test_an_unavailable_ollama_shows_inside_tmux_when_attaching(self) -> None:
        calls, _ = self.run_launch_tmux(True, "job-1,job-3", before_attach=lambda: "ollama serve unavailable: no #1", tty=True)
        attach = calls[-1]
        self.assertEqual(attach[:4], ["tmux", "attach-session", "-t", "=fleet-a"])
        self.assertEqual(attach[4:], [";", "display-message", "-d", "10000", "--", "ollama serve unavailable: no ##1"])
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

    def test_a_switch_shows_its_notice_on_the_client_that_is_switched(self) -> None:
        calls: list = []

        def fake_run(cmd: list, **kwargs: object) -> subprocess.CompletedProcess:
            calls.append(cmd)
            return subprocess.CompletedProcess(cmd, 0, "/dev/pts/8\n", "")

        with mock.patch.object(af.subprocess, "run", side_effect=fake_run):
            af.tmux_attach("switch-client", "fleet-a", "note #1")
        self.assertEqual(calls[0], ["tmux", "display-message", "-p", "#{client_name}"])
        self.assertEqual(calls[1], ["tmux", "switch-client", "-c", "/dev/pts/8", "-t", "=fleet-a", ";", "display-message", "-c", "/dev/pts/8", "-d", "10000", "--", "note ##1"])
        self.assertEqual(len(calls), 2)
        # a tmux that names no client gets the plain switch, and an attach never asks
        calls.clear()
        with mock.patch.object(af.subprocess, "run", side_effect=lambda cmd, **kw: subprocess.CompletedProcess(cmd, 1, "", "")) as run, \
                mock.patch.object(af, "tmux_has_session", return_value=False):
            af.tmux_attach("switch-client", "fleet-a", "note")
        self.assertEqual(run.call_args_list[1].args[0], ["tmux", "switch-client", "-t", "=fleet-a", ";", "display-message", "-d", "10000", "--", "note"])
        with mock.patch.object(af.subprocess, "run", side_effect=fake_run):
            af.tmux_attach("attach-session", "fleet-a", "note")
        self.assertEqual(calls, [["tmux", "attach-session", "-t", "=fleet-a", ";", "display-message", "-d", "10000", "--", "note"]])

    def test_an_attach_that_tmux_cannot_make_says_how_to_attach_by_hand(self) -> None:
        out = io.StringIO()
        with mock.patch.object(af.subprocess, "run", return_value=subprocess.CompletedProcess([], 1)) as run, \
                mock.patch.object(af, "tmux_has_session", return_value=True), contextlib.redirect_stdout(out):
            af.tmux_attach("attach-session", "fleet-a", "note")
            af.tmux_attach("attach-session", "fleet-a")
        self.assertEqual(out.getvalue(), "tmux session ready: fleet-a (attach with: tmux attach -t fleet-a)\n" * 2)
        self.assertEqual(run.call_count, 3)

    def test_an_attach_to_a_session_that_is_gone_does_not_say_how_to_attach(self) -> None:
        out = io.StringIO()
        with mock.patch.object(af.subprocess, "run", return_value=subprocess.CompletedProcess([], 1)), \
                mock.patch.object(af, "tmux_has_session", return_value=False), contextlib.redirect_stdout(out):
            af.tmux_attach("attach-session", "fleet-a")
        self.assertEqual(out.getvalue(), "")

    def test_a_job_launch_or_full_launch_that_validation_refuses_is_one_line(self) -> None:
        duplicated = self.manifest()
        duplicated["Jobs"] = [duplicated["Jobs"][0], dict(duplicated["Jobs"][0])]
        shared = self.manifest()
        shared["Jobs"][1]["Directory"] = shared["Jobs"][0]["Directory"]
        same = f"Jobs job-1 and job-2 use the same worktree: {os.path.normpath(str(self.worktrees[0]))}"
        cases = [
            (duplicated, ("--job", "job-1"), "The Jobs ID is duplicated: job-1"),
            (self.manifest(), ("--job", "job-9"), "The Jobs ID is not configured: job-9"),
            (shared, (), same),  # job-2 is not selected, so the text check refuses it
        ]
        self.save_prefs({"job-1": True, "job-2": False, "job-3": True}, dont_ask=True)
        for manifest, extra, message in cases:
            with self.subTest(extra=extra):
                with mock.patch.object(af.shutil, "which", return_value="/usr/bin/tmux"), \
                        mock.patch.object(af, "is_interactive_session", return_value=False), \
                        mock.patch.object(af.subprocess, "run", side_effect=AssertionError("tmux must not run")):
                    code, out, err = self.run_main(self.main_args(manifest, *extra))
                self.assertEqual((code, out, err), (1, "", message + "\n"))

    # tmux steps whose window or pane is already gone

    PLAN_STEPS = [
        ["new-session", "-d", "-P", "-F", "#{window_id} #{pane_id}", "-s", "a"],
        ["split-window", "-P", "-F", "#{window_id} #{pane_id}", "-h", "-t", "{pane:job-1}"],
        ["split-window", "-P", "-F", "#{window_id} #{pane_id}", "-v", "-t", "{pane:job-2}"],
        ["select-layout", "-t", "{window:job-1}", "tiled"],
    ]
    PLAN_JOBS = ["job-1", "job-2", "job-3", None]

    def plan_run(self, gone: set, extant: set | None = None) -> tuple:
        """A fake tmux. The steps that open a pane print the IDs @1 and %1, %2, ... A step whose target is in gone fails.
        extant holds the IDs (%N or @N) that list-panes still finds. A pane target is =a:@1.%1, so its ID is the last part."""
        calls: list = []
        made = [0]

        def fake_run(cmd: list, **kwargs: object) -> subprocess.CompletedProcess:
            calls.append(cmd)
            target = cmd[cmd.index("-t") + 1].split(":", 1)[-1].split(".")[-1] if "-t" in cmd else None
            if cmd[1] == "list-panes":
                return subprocess.CompletedProcess(cmd, 0 if target in (extant or set()) else 1, "", "can't find pane")
            if target in gone:
                return subprocess.CompletedProcess(cmd, 1, "", "boom")
            if "-P" in cmd:
                made[0] += 1
                return subprocess.CompletedProcess(cmd, 0, f"@1 %{made[0]}\n", "")
            return subprocess.CompletedProcess(cmd, 0, "", "")

        return calls, fake_run

    def test_run_session_plan_names_each_pane_by_the_id_that_tmux_printed(self) -> None:
        calls, fake_run = self.plan_run(set())
        with mock.patch.object(af.subprocess, "run", side_effect=fake_run), mock.patch.object(af, "tmux_has_session", return_value=True):
            self.assertEqual(af.run_session_plan("a", self.PLAN_STEPS, self.PLAN_JOBS), {})
        # D-2: the target names the session too, so that an ID of another session or server is refused
        self.assertEqual([c[-3:] if c[1] == "select-layout" else c[c.index("-t") + 1] if "-t" in c else "-" for c in calls], ["-", "=a:@1.%1", "=a:@1.%2", ["-t", "=a:@1", "tiled"]])
        # the plan itself is not changed, so that it can be shown and run again
        self.assertEqual(self.PLAN_STEPS[1][-1], "{pane:job-1}")

    def test_run_session_plan_reports_the_jobs_of_steps_whose_target_is_gone_and_goes_on(self) -> None:
        # job-1 exited at once: the pane that job-2 opens from is gone, and so job-3, which opens from job-2, cannot open either.
        calls, fake_run = self.plan_run({"%1"})
        with mock.patch.object(af.subprocess, "run", side_effect=fake_run), mock.patch.object(af, "tmux_has_session", return_value=True):
            self.assertEqual(af.run_session_plan("a", self.PLAN_STEPS, self.PLAN_JOBS), {"job-2": "job-1", "job-3": "job-1"})
        steps = [c for c in calls if c[1] != "list-panes"]
        self.assertEqual([c[1] for c in steps], ["new-session", "split-window", "select-layout"])  # no call for job-3
        self.assertEqual(steps[-1][-3:], ["-t", "=a:@1", "tiled"])  # the window is still there, so its layout is set

    def test_run_session_plan_names_the_job_that_exited(self) -> None:
        # job-2 exited at once. job-3 opens from its pane, and the pane of job-1 is fine.
        calls, fake_run = self.plan_run({"%2"})
        with mock.patch.object(af.subprocess, "run", side_effect=fake_run), mock.patch.object(af, "tmux_has_session", return_value=True):
            self.assertEqual(af.run_session_plan("a", self.PLAN_STEPS, self.PLAN_JOBS), {"job-3": "job-2"})

    def test_run_session_plan_raises_when_the_session_and_the_target_are_there(self) -> None:
        # D-4: any other failure is a real one, so the error shows. Here tmux refuses a split of a pane that exists.
        calls, fake_run = self.plan_run({"%1"}, extant={"%1"})
        with mock.patch.object(af.subprocess, "run", side_effect=fake_run), mock.patch.object(af, "tmux_has_session", return_value=True):
            with self.assertRaises(subprocess.CalledProcessError) as caught:
                af.run_session_plan("a", self.PLAN_STEPS, self.PLAN_JOBS)
        self.assertEqual(caught.exception.cmd[:2], ["tmux", "split-window"])
        self.assertEqual(caught.exception.stderr, "boom")
        # a session that is gone ends the plan
        calls, fake_run = self.plan_run({"%1"})
        with mock.patch.object(af.subprocess, "run", side_effect=fake_run), mock.patch.object(af, "tmux_has_session", return_value=False):
            self.assertIsNone(af.run_session_plan("a", self.PLAN_STEPS, self.PLAN_JOBS))
        # the first step has no session to fall back on
        with mock.patch.object(af.subprocess, "run", return_value=subprocess.CompletedProcess([], 1, "", "no server")):
            with self.assertRaises(subprocess.CalledProcessError):
                af.run_session_plan("a", self.PLAN_STEPS, self.PLAN_JOBS)

    def test_run_session_plan_reads_the_target_only_among_the_options_of_tmux(self) -> None:
        # P6-1: a job's Args can end with -t, or hold -t and a value that looks like a placeholder. They are the client's.
        manifest = self.manifest()
        manifest["Jobs"][0]["Args"] = ["agents", "-t"]
        manifest["Jobs"][1]["Args"] = ["-t", "{pane:job-1}"]
        manifest["Jobs"][2]["Args"] = ["-t", "{window:job-1}", "-t"]
        session_plan = af.build_launch_plan(manifest, self.install)["Sessions"][0]
        session = session_plan["SessionName"]
        calls: list = []

        def fake_run(cmd: list, **kwargs: object) -> subprocess.CompletedProcess:
            calls.append(cmd)
            return subprocess.CompletedProcess(cmd, 0, f"@1 %{len(calls)}\n" if "-P" in cmd else "", "")

        with mock.patch.object(af.subprocess, "run", side_effect=fake_run), mock.patch.object(af, "tmux_has_session", return_value=True):
            self.assertEqual(af.run_session_plan(session, session_plan["TmuxCommands"], session_plan["StepJobs"]), {})
        self.assertEqual([c[1] for c in calls], ["new-session", "split-window", "split-window", "select-layout"])
        self.assertEqual(calls[0][-2:], ["agents", "-t"])  # the client's words reach tmux as they are
        self.assertEqual(calls[1][-2:], ["-t", "{pane:job-1}"])
        self.assertEqual(calls[2][-3:], ["-t", "{window:job-1}", "-t"])
        # tmux's own target is the one that was filled in
        self.assertEqual([c[c.index("-t") + 1] for c in calls[1:]], [f"={session}:@1.%1", f"={session}:@1.%1", f"={session}:@1"])
        # the same with one job, whose step has no target at all, and in the JobWindows layout
        for layout in ("SingleWindow", "JobWindows"):
            manifest["JobsLayout"] = layout
            manifest["Jobs"] = manifest["Jobs"][:1]
            manifest["Jobs"][0]["Args"] = ["-t", "{pane:job-1}"]
            only = af.build_launch_plan(manifest, self.install)["Sessions"][0]
            calls.clear()
            with mock.patch.object(af.subprocess, "run", side_effect=fake_run), mock.patch.object(af, "tmux_has_session", return_value=True):
                self.assertEqual(af.run_session_plan(only["SessionName"], only["TmuxCommands"], only["StepJobs"]), {})
            self.assertEqual([c[1] for c in calls], ["new-session"])
            self.assertEqual(calls[0][-2:], ["-t", "{pane:job-1}"])

    def test_a_failed_first_step_raises_an_error_that_carries_the_text_of_tmux(self) -> None:
        # D-4: the steps capture the output of tmux, so the error has to carry it or the person never sees why.
        failure = subprocess.CompletedProcess(["tmux", "new-session"], 1, "", "duplicate session: a\n")
        with mock.patch.object(af.subprocess, "run", return_value=failure):
            with self.assertRaises(subprocess.CalledProcessError) as caught:
                af.run_session_plan("a", self.PLAN_STEPS, self.PLAN_JOBS)
        self.assertEqual(str(caught.exception), "tmux new-session failed: duplicate session: a")
        # a failure that wrote nothing still says which command failed
        silent = subprocess.CompletedProcess(["tmux", "new-session"], 3, "", "")
        with mock.patch.object(af.subprocess, "run", return_value=silent):
            with self.assertRaises(subprocess.CalledProcessError) as caught:
                af.run_session_plan("a", self.PLAN_STEPS, self.PLAN_JOBS)
        self.assertEqual(str(caught.exception), "tmux new-session failed: exit code 3")
        # the record of the jobs does the same
        record = subprocess.CompletedProcess(["tmux", "set-option"], 1, "", "no such option")
        with mock.patch.object(af.subprocess, "run", return_value=record), mock.patch.object(af, "tmux_has_session", return_value=True):
            with self.assertRaisesRegex(subprocess.CalledProcessError, "tmux set-option failed: no such option"):
                af.tmux_record_jobs("a", "job-1")

    def test_a_profile_name_that_ends_with_a_newline_is_refused(self) -> None:
        # D-5
        self.assertEqual(af.validate_profile_name("agents"), "agents")
        with self.assertRaises(ValueError):
            af.validate_profile_name("agents\n")

    def test_run_session_plan_refuses_a_step_that_prints_no_ids(self) -> None:
        with mock.patch.object(af.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "ready\n", "")):
            with self.assertRaisesRegex(RuntimeError, "job-1"):
                af.run_session_plan("a", self.PLAN_STEPS, self.PLAN_JOBS)

    def test_tmux_record_jobs_raises_when_the_session_is_there(self) -> None:
        # D-4: the record fails for a reason other than a session that ended.
        failure = subprocess.CompletedProcess(["tmux"], 1, "", "boom")
        with mock.patch.object(af.subprocess, "run", return_value=failure), mock.patch.object(af, "tmux_has_session", return_value=True):
            with self.assertRaises(subprocess.CalledProcessError):
                af.tmux_record_jobs("a", "job-1")
        with mock.patch.object(af.subprocess, "run", return_value=failure), mock.patch.object(af, "tmux_has_session", return_value=False):
            self.assertFalse(af.tmux_record_jobs("a", "job-1"))
        with mock.patch.object(af.subprocess, "run", return_value=subprocess.CompletedProcess(["tmux"], 0)):
            self.assertTrue(af.tmux_record_jobs("a", "job-1"))

    def test_a_plan_names_the_job_of_each_step_that_opens_a_pane(self) -> None:
        manifest = self.manifest()
        manifest["Jobs"][0]["Tab"] = "second"
        plan = af.build_launch_plan(manifest, self.install)
        session = plan["Sessions"][0]
        self.assertEqual(len(session["StepJobs"]), len(session["TmuxCommands"]))
        self.assertEqual([c[0] for c in session["TmuxCommands"]], ["new-session", "new-window", "split-window", "select-layout"])
        self.assertEqual(session["StepJobs"], ["job-1", "job-2", "job-3", None])
        manifest["JobsLayout"] = "JobWindows"
        self.assertEqual([s["StepJobs"] for s in af.build_launch_plan(manifest, self.install)["Sessions"]], [["job-1"], ["job-2"], ["job-3"]])

    def test_a_launch_names_the_jobs_that_did_not_open_and_records_the_others(self) -> None:
        plan = {"Sessions": [{
            "SessionName": "fleet-a",
            "TmuxCommands": self.PLAN_STEPS[:3],
            "StepJobs": self.PLAN_JOBS[:3],
            "Jobs": [{"Id": "job-1"}, {"Id": "job-2"}, {"Id": "job-3"}],
        }]}
        calls, fake_run = self.plan_run({"%2"})
        recorded: list = []

        def run(cmd: list, **kwargs: object) -> subprocess.CompletedProcess:
            recorded.append(cmd)
            return fake_run(cmd, **kwargs)

        out = io.StringIO()
        with mock.patch.object(af.shutil, "which", return_value="/usr/bin/tmux"), \
                mock.patch.object(af, "build_launch_plan", return_value=plan), \
                mock.patch.object(af, "tmux_has_session", side_effect=[False, True]), \
                mock.patch.object(af.subprocess, "run", side_effect=run), \
                contextlib.redirect_stdout(out):
            code = af.launch_tmux(self.manifest(), self.install)
        self.assertEqual(code, 1)
        # D-F2: the line names the job that could not open, and the job that exited, which is not the same one
        line = "job-3 did not open in tmux session fleet-a, because job-2 exited as soon as it started."
        self.assertEqual(out.getvalue().splitlines()[0], line)
        self.assertEqual(recorded[-1], ["tmux", "set-option", "-t", "=fleet-a:", "@agent_fleet_jobs", "job-1,job-2"])

    def launch_that_fails_after_opening(self, adding: bool, failure: str, recorded: str = "job-1", also_recorded: str = "") -> tuple:
        """A launch whose step fails in the way that failure names ("step", "no-ids" or "interrupt"), after panes opened.

        A new session runs the first three steps of PLAN_STEPS: job-1 and job-2 open, and the step of job-3 fails.
        A running session that holds recorded gets job-2 and job-3 in a new window: job-2 opens, and the split for job-3 fails.
        also_recorded is what the record holds when it is read again, as when another launch has added a job meanwhile.
        Returns the error that the launch raised, the tmux calls, and the output.
        """
        calls: list = []
        opened = [0]
        opens_before_failure = 1 if adding else 2
        reads = [0]
        has_session_calls = [0]

        def fake_run(cmd: list, **kwargs: object) -> subprocess.CompletedProcess:
            calls.append(cmd)
            if cmd[1] == "show-options":
                if not adding:
                    return subprocess.CompletedProcess(cmd, 1, "", "unknown option")
                reads[0] += 1
                return subprocess.CompletedProcess(cmd, 0, (also_recorded if reads[0] > 1 and also_recorded else recorded) + "\n", "")
            if cmd[1] == "list-panes":
                return subprocess.CompletedProcess(cmd, 0, "", "")  # the target of the failed step is there
            if "-P" in cmd:
                if opened[0] == opens_before_failure:
                    if failure == "interrupt":
                        raise KeyboardInterrupt()
                    if failure == "no-ids":
                        return subprocess.CompletedProcess(cmd, 0, "ready\n", "")
                    return subprocess.CompletedProcess(cmd, 1, "", "boom")
                opened[0] += 1
                return subprocess.CompletedProcess(cmd, 0, f"@1 %{opened[0]}\n", "")
            return subprocess.CompletedProcess(cmd, 0, "", "")

        def has_session(session: str) -> bool:
            has_session_calls[0] += 1
            return adding or has_session_calls[0] > 1  # a new session is made by the first step

        jobs = af.build_launch_plan(self.manifest(), self.install)["Sessions"][0]["Jobs"]
        plan = {"Sessions": [{"SessionName": "fleet-a", "TmuxCommands": self.PLAN_STEPS[:3], "StepJobs": self.PLAN_JOBS[:3], "Jobs": jobs}]}
        out = io.StringIO()
        raised: BaseException | None = None
        with mock.patch.object(af.shutil, "which", return_value="/usr/bin/tmux"), \
                mock.patch.object(af, "build_launch_plan", return_value=plan), \
                mock.patch.object(af, "tmux_has_session", side_effect=has_session), \
                mock.patch.object(af.subprocess, "run", side_effect=fake_run), \
                contextlib.redirect_stdout(out):
            try:
                af.launch_tmux(self.manifest(), self.install)
            except BaseException as exc:  # the test reads which error left
                raised = exc
        return raised, calls, out.getvalue()

    def set_options(self, calls: list) -> list:
        return [c[-1] for c in calls if c[1] == "set-option"]

    def test_a_launch_that_fails_part_way_records_the_panes_that_opened(self) -> None:
        # Pass 13: a step that failed after a pane opened left that pane unrecorded. On a new session there was no record at
        # all, so every later launch said "started by an older Fleet", and on a running one the next launch opened it twice.
        for adding, recorded in ((False, "job-1,job-2"), (True, "job-1,job-2")):
            for failure, error in (("step", af.TmuxStepError), ("no-ids", RuntimeError), ("interrupt", KeyboardInterrupt)):
                with self.subTest(adding=adding, failure=failure):
                    raised, calls, out = self.launch_that_fails_after_opening(adding, failure)
                    # the error is the one that the step gave, and nothing was printed about the jobs
                    self.assertIsInstance(raised, error)
                    self.assertEqual(out, "")
                    self.assertEqual(self.set_options(calls), [recorded])
        # a step that fails before any pane opened writes no record
        opened: list = []
        with mock.patch.object(af.subprocess, "run", return_value=subprocess.CompletedProcess([], 1, "", "no server")), \
                mock.patch.object(af, "tmux_has_session", return_value=False):
            with self.assertRaises(af.TmuxStepError):
                af.run_session_plan("fleet-a", self.PLAN_STEPS, self.PLAN_JOBS, opened=opened)
        self.assertEqual(opened, [])

    def test_the_record_of_a_failed_launch_keeps_the_error_that_left(self) -> None:
        # a record that cannot be made must not replace the error of the step: it is a failure of the same server
        for failure, error in (("step", af.TmuxStepError), ("interrupt", KeyboardInterrupt)):
            with self.subTest(failure=failure), mock.patch.object(af, "tmux_record_jobs", side_effect=af.TmuxStepError(1, ["tmux", "set-option"], "", "other")):
                raised, _, _ = self.launch_that_fails_after_opening(False, failure)
                self.assertIsInstance(raised, error)
                self.assertNotIn("other", str(raised))

    def test_a_job_that_another_launch_recorded_meanwhile_stays_in_the_record(self) -> None:
        # the record is read again just before it is written, so only the last moment is open to a second launch
        raised, calls, _ = self.launch_that_fails_after_opening(True, "step", recorded="job-1", also_recorded="job-1,job-9")
        self.assertIsInstance(raised, af.TmuxStepError)
        self.assertEqual(self.set_options(calls), ["job-1,job-9,job-2"])
        # a record that cannot be read again is not replaced by less than the launch read
        with mock.patch.object(af, "tmux_session_jobs", return_value=None), \
                mock.patch.object(af.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "", "")) as run:
            self.assertTrue(af.tmux_add_recorded_jobs("fleet-a", ["job-1"], ["job-2"]))
        self.assertEqual(run.call_args.args[0][-1], "job-1,job-2")
        # a session that ended reports that, and records nothing
        with mock.patch.object(af, "tmux_session_jobs", return_value=None), mock.patch.object(af, "tmux_has_session", return_value=False), \
                mock.patch.object(af.subprocess, "run", return_value=subprocess.CompletedProcess([], 1, "", "no session")):
            self.assertFalse(af.tmux_add_recorded_jobs("fleet-a", ["job-1"], ["job-2"]))

    def test_a_status_or_plan_of_a_manifest_that_cannot_be_read_is_one_line(self) -> None:
        # D-3: the read raised before the try, so a manifest that is missing or not JSON ended in a traceback.
        # D-F6: a JSON value that is not an object did the same later. D-F7: the line says why.
        broken = self.work / "broken.json"
        broken.write_text("{ not json", encoding="utf-8")
        missing = self.work / "missing.json"
        for name, text in (("array.json", "[]"), ("string.json", '"text"'), ("null.json", "null"), ("number.json", "5")):
            (self.work / name).write_text(text, encoding="utf-8")
        (self.work / "bytes.json").write_bytes(bytes([0x7B, 0xFF, 0x7D]))  # not UTF-8
        folder = self.work / "folder.json"
        folder.mkdir()
        cases = [
            (broken, f"The Fleet manifest cannot be read: {broken} (Expecting property name enclosed in double quotes: line 1 column 3 (char 2))"),
            (missing, f"The Fleet manifest is missing: {missing}"),
        ] + [(self.work / name, f"The Fleet manifest cannot be read: {self.work / name} (the JSON value is not an object)") for name in ("array.json", "string.json", "null.json", "number.json")]
        for path, message in cases:
            for extra in (("--status",), ("--status", "--json"), ("--print-plan",)):
                with self.subTest(path=path.name, extra=extra):
                    code, out, err = self.run_main(["--manifest", str(path), "--install-root", str(self.install), *extra])
                    if extra == ("--status", "--json"):
                        self.assert_status_failure_document(code, out, err, message)
                    elif extra == ("--status",):
                        self.assertEqual((code, out, err), (2, "", f"Fleet status unavailable: {message}\n"))
                    else:
                        self.assertEqual((code, out, err), (1, "", message + "\n"))
        # a file that cannot be decoded, and a path that is no file: the reason is the one that Python gives
        for path, reason in ((self.work / "bytes.json", "codec can't decode"), (folder, "")):
            with self.subTest(path=path.name):
                code, out, err = self.run_main(["--manifest", str(path), "--install-root", str(self.install), "--print-plan"])
                self.assertEqual((code, out), (1, ""))
                self.assertEqual(len(err.splitlines()), 1)
                self.assertTrue(err.startswith(f"The Fleet manifest cannot be read: {path} ("), err)
                self.assertIn(reason, err)
                self.assertNotIn("Traceback", err)

    def test_every_mode_that_reads_the_manifest_gives_one_line_when_it_is_missing_or_broken(self) -> None:
        # Pass 12: only --status and --print-plan said so. A launch and the other modes ended in a Python traceback.
        broken = self.work / "broken.json"
        broken.write_text("{ not json", encoding="utf-8")
        missing = self.work / "missing.json"
        cases = [
            (missing, f"The Fleet manifest is missing: {missing}"),
            (broken, f"The Fleet manifest cannot be read: {broken} (Expecting property name enclosed in double quotes: line 1 column 3 (char 2))"),
        ]
        modes = [(), ("--select",), ("--job", "job-1"), ("--open-tab", "--client", "Claude"), ("--update",), ("--dispatch", "--client", "Claude", "--prompt", "x"), ("--queue", "--thread", "t", "--message", "m")]
        # Pass 13: --new-worktree ended in a traceback and --clean-worktree went on without the manifest. Neither reads a
        # manifest that is not a file, as on Windows, so only the broken one is a case for them.
        file_modes = [("--new-worktree", str(self.work / "new-worktree")), ("--clean-worktree", str(self.worktrees[0]), "--dry-run")]
        for path, message in cases:
            for extra in modes + (file_modes if path.is_file() else []):
                with self.subTest(path=path.name, extra=extra):
                    code, out, err = self.run_main(["--manifest", str(path), "--install-root", str(self.install), *extra])
                    self.assertEqual((code, out, err), (1, "", message + "\n"))
        self.assertFalse((self.work / "new-worktree").exists())

    def test_a_refusal_or_a_failed_tool_outside_the_manifest_is_one_line_too(self) -> None:
        # Pass 13 sweep: no tmux on PATH, --rollback with no backup, --init over a manifest and a tmux failure of
        # --open-tab ended in a Python traceback.
        manifest_path = self.write_manifest(self.manifest())
        base = ["--manifest", str(manifest_path), "--install-root", str(self.install)]
        with mock.patch.object(af.shutil, "which", return_value=None):
            for extra in ((), ("--job", "job-1")):
                with self.subTest(no_tmux=extra):
                    code, out, err = self.run_main([*base, *extra])
                    self.assertEqual((code, err), (1, "Agent Fleet on macOS/Linux requires tmux on PATH.\n"))
        code, _, err = self.run_main([*base, "--rollback"])
        self.assertEqual((code, err), (1, "No previous Unix Agent Fleet runtime is available for rollback.\n"))
        code, _, err = self.run_main([*base, "--init", "--worktree", str(self.worktrees[0])])
        self.assertEqual((code, err), (1, f"The manifest already exists: {manifest_path}\n"))
        with mock.patch.object(af.shutil, "which", return_value="/usr/bin/tmux"), \
                mock.patch.object(af.subprocess, "run", side_effect=subprocess.CalledProcessError(1, ["tmux", "new-session"])):
            code, _, err = self.run_main([*base, "--open-tab", "--client", "Claude"])
        self.assertEqual(code, 1)
        self.assertEqual(len(err.splitlines()), 1, err)
        self.assertNotIn("Traceback", err)

    def test_a_manifest_of_the_wrong_shape_is_one_line_in_every_mode_that_uses_it(self) -> None:
        # The JSON is valid, but a field is not what the mode needs: dispatch, queue and the worktree commands said so in a traceback.
        shapes = {
            "no client": ({}, ("--dispatch", "--client", "Claude", "--directory", "{wt}", "--prompt", "x"), "Claude must be an absolute path."),
            "no codex": ({}, ("--queue", "--thread", "t", "--message", "m"), "Codex must be an absolute path."),
            "copy list": ({"WorktreeCopyFiles": 5}, ("--new-worktree", "{new}", "--repository", "{repo}"), "WorktreeCopyFiles must be an array of relative file paths."),
        }
        for label, (content, extra, message) in shapes.items():
            with self.subTest(label):
                path = self.work / "shape.json"
                path.write_text(json.dumps(content), encoding="utf-8")
                words = [word.format(wt=self.worktrees[0], new=self.work / "shaped", repo=self.repo) for word in extra]
                code, out, err = self.run_main(["--manifest", str(path), "--install-root", str(self.install), *words])
                self.assertEqual((code, out, err), (1, "", message + "\n"))
        self.assertFalse((self.work / "shaped").exists())
        # a refusal of the worktree commands is one line too
        code, out, err = self.run_main(["--manifest", str(self.work / "none.json"), "--install-root", str(self.install), "--clean-worktree", str(self.repo)])
        self.assertEqual((code, out), (1, ""))
        self.assertTrue(err.startswith("Refusing to remove the main Git repository checkout: "), err)
        self.assertEqual(len(err.splitlines()), 1)

    def test_clean_worktree_does_not_drop_the_protection_of_a_manifest_that_it_cannot_read(self) -> None:
        # Pass 13: a manifest that was not JSON was skipped, so --clean-worktree removed a worktree that the manifest configures.
        adhoc = self.work / "adhoc"
        af.new_worktree(str(self.repo), str(adhoc), base_ref="HEAD", branch="feat/protected")
        manifest = self.manifest()
        manifest["Jobs"][0]["Directory"] = str(adhoc)
        path = self.write_manifest(manifest)
        args = ["--install-root", str(self.install), "--clean-worktree", str(adhoc), "--dry-run"]
        code, out, err = self.run_main(["--manifest", str(path), *args])
        self.assertEqual((code, out), (1, ""))
        self.assertIn("Refusing to remove a worktree configured in Agent Fleet", err)
        # the same manifest, broken: refused as a manifest, not read as no manifest
        path.write_text(path.read_text(encoding="utf-8") + " x", encoding="utf-8")
        code, out, err = self.run_main(["--manifest", str(path), *args])
        self.assertEqual((code, out), (1, ""))
        self.assertTrue(err.startswith(f"The Fleet manifest cannot be read: {path} ("), err)
        self.assertEqual(len(err.splitlines()), 1)
        # no manifest at all protects nothing and is not an error, as on Windows
        code, out, err = self.run_main(["--manifest", str(self.work / "none.json"), *args])
        self.assertEqual((code, json.loads(out)["Result"], err), (0, "dry-run", ""))

    def test_known_worktrees_skips_a_manifest_of_a_profile_whose_shape_is_wrong(self) -> None:
        # a profile's manifest that is not an object, or whose Jobs are not objects, protects nothing and ends no command
        profiles = self.install / "profiles"
        for name, text in (("array", "[]"), ("jobs-text", '{"Jobs": "x"}'), ("job-null", '{"Jobs": [null, 5, {"Directory": 7}]}'), ("deep", "[" * 100000), ("bytes", None)):
            folder = profiles / name
            folder.mkdir(parents=True)
            if text is None:
                (folder / "manifest.json").write_bytes(bytes([0x7B, 0xFF, 0x7D]))
            else:
                (folder / "manifest.json").write_text(text, encoding="utf-8")
        good = profiles / "good"
        good.mkdir()
        (good / "manifest.json").write_text(json.dumps(self.manifest()), encoding="utf-8")
        dirs, _ = af.known_worktrees(self.install, self.work / "none.json")
        self.assertEqual(dirs, {af.resolve_final_dir(str(wt)) for wt in self.worktrees})

    def test_a_launch_without_stdin_does_not_look_for_a_terminal(self) -> None:
        # D-2: sys.stdin is None when file descriptor 0 is closed.
        with mock.patch.object(af.sys, "stdin", None):
            self.assertFalse(af.has_terminal())
            self.assertFalse(af.is_interactive_session())
        out = io.StringIO()
        with mock.patch.object(af.shutil, "which", return_value="/usr/bin/tmux"), \
                mock.patch.object(af.sys, "stdin", None), \
                mock.patch.object(af, "build_launch_plan", return_value={"Sessions": [{"SessionName": "fleet-a", "TmuxCommands": [], "Jobs": []}]}), \
                mock.patch.object(af, "tmux_has_session", return_value=True), \
                mock.patch.object(af, "tmux_attach") as attach, \
                mock.patch.object(af, "tmux_session_jobs", return_value=[]), \
                contextlib.redirect_stdout(out):
            self.assertEqual(af.launch_tmux(self.manifest(), self.install), 0)
        attach.assert_not_called()
        self.assertIn("tmux session ready: fleet-a", out.getvalue())

    def test_a_notice_that_ends_with_a_semicolon_is_escaped_for_tmux(self) -> None:
        self.assertEqual(af.tmux_text("note;"), "note\\;")
        self.assertEqual(af.tmux_text("#1;"), "##1\\;")
        self.assertEqual(af.tmux_text("a;b"), "a;b")
        self.assertEqual(af.tmux_text("none"), "none")
        # % starts a strftime conversion in display-message, so it is doubled like #
        self.assertEqual(af.tmux_text("100% at %H"), "100%% at %%H")
        calls: list = []
        with mock.patch.object(af.subprocess, "run", side_effect=lambda cmd, **kw: calls.append(cmd) or subprocess.CompletedProcess(cmd, 0)):
            af.tmux_attach("attach-session", "fleet-a", "path: /opt/x;")
        self.assertEqual(calls, [["tmux", "attach-session", "-t", "=fleet-a", ";", "display-message", "-d", "10000", "--", "path: /opt/x\\;"]])

    def test_a_job_value_that_tmux_would_read_as_a_separator_is_refused_by_validation(self) -> None:
        semicolon_dir = self.root / "semi;"
        semicolon_dir.mkdir()
        cases = [
            (lambda m: m["Jobs"][0].update(Args=["--a", "x;"]), "A Jobs Args entry for job-1 cannot end with a semicolon, because tmux reads it as a command separator."),
            (lambda m: m["Jobs"][0].update(Args=[";"]), "A Jobs Args entry for job-1 cannot end with a semicolon, because tmux reads it as a command separator."),
            (lambda m: m["Jobs"][0].update(Env={"K": "a;"}), "The Jobs Env value of K for job-1 cannot end with a semicolon, because tmux reads it as a command separator."),
            # pass 9: the key is an argument of its own for an empty value (env -u KEY;), and part of NAME=value otherwise
            (lambda m: m["Jobs"][0].update(Env={"K;": ""}), "The Jobs Env key K; for job-1 cannot end with a semicolon, because tmux reads it as a command separator."),
            (lambda m: m["Jobs"][0].update(Env={"K;": "v"}), "The Jobs Env key K; for job-1 cannot end with a semicolon, because tmux reads it as a command separator."),
            (lambda m: m["Jobs"][0].update(Env={";": "v"}), "The Jobs Env key ; for job-1 cannot end with a semicolon, because tmux reads it as a command separator."),
            (lambda m: m["Jobs"][0].update(Env={"-x": "v"}), "The Jobs Env key -x for job-1 cannot start with '-', because env would read it as an option."),
            (lambda m: m["Jobs"][0].update(Env={"-u": ""}), "The Jobs Env key -u for job-1 cannot start with '-', because env would read it as an option."),
            (lambda m: m["Jobs"][0].update(Env={"--": "v"}), "The Jobs Env key -- for job-1 cannot start with '-', because env would read it as an option."),
            (lambda m: m["Jobs"][0].update(Env={"K\x00": "v"}), "The Jobs Env for job-1 cannot contain a NUL character in a key or value."),
            (lambda m: m["Jobs"][0].update(Env={"K": "a\x00b"}), "The Jobs Env for job-1 cannot contain a NUL character in a key or value."),
            (lambda m: m["Jobs"][0].update(Args=["a\x00b"]), "A Jobs Args entry for job-1 cannot contain a NUL character."),
            (lambda m: m["Jobs"][0].update(Directory=str(semicolon_dir)), f"The Jobs directory for job-1 cannot contain a semicolon: {semicolon_dir}"),
        ]
        for change, message in cases:
            with self.subTest(message=message):
                manifest = self.manifest()
                change(manifest)
                with self.assertRaises(ValueError) as caught:
                    af.build_launch_plan(manifest, self.install)
                self.assertEqual(str(caught.exception), message)
        # a semicolon inside an argument is not a separator, and the job that is not selected is not checked
        manifest = self.manifest()
        manifest["Jobs"][0]["Args"] = ["--prompt", "a; b", "c;d"]
        manifest["Jobs"][1]["Args"] = ["x;"]
        plan = af.build_launch_plan(manifest, self.install, job_ids=["job-1", "job-3"])
        self.assertEqual([j["Id"] for j in plan["Sessions"][0]["Jobs"]], ["job-1", "job-3"])

    def test_an_env_key_with_other_special_characters_is_kept_as_written(self) -> None:
        # Only a leading - and a trailing ; are refused. A space, a newline, #, %, or a semicolon in the middle reaches the client as written.
        for key in ("A B", "A\nB", "A#B", "A%HB", "A;B", ";A", "a-b", "A\\", "A\\;B"):
            with self.subTest(key=key):
                manifest = self.manifest()
                manifest["Jobs"][0]["Env"] = {key: "v"}
                job = af.build_launch_plan(manifest, self.install)["Sessions"][0]["Jobs"][0]
                self.assertEqual(job["NativeEnv"], {key: "v"})
                manifest["Jobs"][0]["Env"] = {key: ""}
                self.assertEqual(af.build_launch_plan(manifest, self.install)["Sessions"][0]["Jobs"][0]["NativeEnv"], {key: ""})

    def test_a_launch_attaches_only_when_stdin_and_stdout_are_terminals(self) -> None:
        class Terminal(io.StringIO):
            def isatty(self) -> bool:
                return True

        for stdin_tty, stdout_tty in ((False, True), (True, False), (False, False)):
            out = Terminal() if stdout_tty else io.StringIO()
            with mock.patch.object(af.shutil, "which", return_value="/usr/bin/tmux"), \
                    mock.patch.object(af.sys, "stdin", Terminal() if stdin_tty else io.StringIO()), \
                    mock.patch.object(af, "build_launch_plan", return_value={"Sessions": [{"SessionName": "fleet-a", "TmuxCommands": [], "Jobs": []}]}), \
                    mock.patch.object(af, "tmux_has_session", return_value=True), \
                    mock.patch.object(af, "tmux_attach") as attach, \
                    mock.patch.object(af, "tmux_session_jobs", return_value=[]), \
                    contextlib.redirect_stdout(out):
                self.assertEqual(af.launch_tmux(self.manifest(), self.install), 0)
            attach.assert_not_called()
            self.assertIn("tmux session ready: fleet-a (attach with: tmux attach -t fleet-a)", out.getvalue())

    def test_a_job_that_is_missing_from_a_job_windows_session_says_how_to_open_it_inside_tmux(self) -> None:
        # Only a JobWindows session can lack its own job, and it keeps the older message and exit code.
        calls, out = self.run_launch_tmux(True, "job-1", before_attach=lambda: "ollama serve unavailable: x", tty=True, layout="JobWindows", code=1)
        line = fleet_message("N6", session="fleet-a", ids="job-3")
        self.assertIn(line, out)
        self.assertEqual(self.opening_steps(calls), [])
        self.assertEqual(calls[-1][4:], [";", "display-message", "-d", "10000", "--", f"{line} ollama serve unavailable: x"])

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
        self.assertNotIn("ollama serve:", out)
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
            note = af.parse_ollama_env(manifest)[1]
            self.assertIn(note, (fleet_message("O11"), fleet_message("O12")))
            for result, state, message in ((selected, "unavailable", note), (disabled, "disabled", fleet_message("O1")), (started, "unavailable", note)):
                self.assertEqual(result["State"], state, repr(bad))
                self.assertEqual(result["Message"], message, repr(bad))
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
            code, _, err = self.run_main(self.main_args(manifest))
        self.assertEqual(code, 1)
        self.assertNotIn("Traceback", err)
        self.assertEqual(len(err.splitlines()), 1, err)
        start.assert_called_once()
        # a launch that fails after it called before_attach does not start the service twice
        def late_failure(*args: object, **kwargs: object) -> int:
            kwargs["before_attach"]()
            raise subprocess.CalledProcessError(1, ["tmux", "attach-session"])

        with mock.patch.object(af, "launch_tmux", side_effect=late_failure), \
                mock.patch.object(af, "start_ollama_server", return_value=started) as start:
            code, _, err = self.run_main(self.main_args(manifest))
        self.assertEqual((code, len(err.splitlines())), (1, 1), err)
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
        self.assertEqual(err, fleet_message("N4", error=PermissionError(13, "denied")) + "\n")
        self.assertTrue(err.startswith("Agent Fleet could not save your launch choice, so it started nothing: "), err)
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

    def test_a_git_that_times_out_or_cannot_run_leaves_the_git_state_unavailable(self) -> None:
        # Pass 14: a Git call that took over 3 seconds raised TimeoutExpired out of -Status, a traceback. Windows returns the empty state.
        unavailable = {"State": "unavailable", "Branch": None, "Head": None, "DirtyCount": None, "Ahead": None, "Behind": None}
        for error in (subprocess.TimeoutExpired(["git"], 3), OSError("git is gone"), subprocess.CalledProcessError(1, ["git"])):
            with self.subTest(error=type(error).__name__), mock.patch.object(af.subprocess, "run", side_effect=error):
                self.assertEqual(af.git_status(str(self.worktrees[0])), unavailable)
        real_run = subprocess.run

        def slow_git(cmd: list, *args: object, **kwargs: object) -> subprocess.CompletedProcess:
            if cmd[0] == "git":
                raise subprocess.TimeoutExpired(cmd, 3)
            return real_run(cmd, *args, **kwargs)  # tmux, where there is one, answers

        with mock.patch.object(af.subprocess, "run", side_effect=slow_git):
            code, out, err = self.run_main(self.main_args(self.manifest(), "--status"))
        self.assertEqual((code, err), (0, ""))
        self.assertEqual(out.count("git unavailable"), 3)

    @unittest.skipIf(os.name == "nt", "Windows cannot name a branch with bytes that are not UTF-8")
    def test_a_branch_name_that_is_not_utf8_is_shown_and_does_not_stop_the_status(self) -> None:
        # A non-UTF-8 branch raised UnicodeDecodeError, so the whole -Status was unavailable instead of one job's name.
        # A repository of its own: the shared worktrees keep their branch for the other tests.
        with tempfile.TemporaryDirectory() as repo:
            subprocess.run(["git", "init", "-q", repo], check=True)
            subprocess.run([b"git", b"-C", os.fsencode(repo), b"checkout", b"-q", b"-b", b"caf\xe9"], check=True)
            state = af.git_status(repo)
        self.assertEqual(state["State"], "observed")
        self.assertEqual(state["Branch"], "caf" + chr(0xFFFD))

    @unittest.skipIf(os.name == "nt", "the stub client is a script that starts through its shebang line")
    def test_a_claude_client_whose_output_is_not_utf8_does_not_stop_the_status(self) -> None:
        # Pass 17: the sessions were decoded strictly, so one byte that is not UTF-8 made the whole --status unavailable.
        stub = self.work / "claude-not-utf8"
        not_utf8 = bytes([91, 123, 34, 105, 100, 34, 58, 34, 99, 97, 102, 255, 34, 125, 93])  # [{"id":"caf<0xFF>"}]
        stub.write_text(f"#!{sys.executable}\nimport sys\nsys.stdout.buffer.write(bytes({list(not_utf8)}))\n", encoding="utf-8")
        stub.chmod(stub.stat().st_mode | stat.S_IXUSR)
        self.assertEqual(af.claude_sessions(str(stub)), {"State": "observed", "Sessions": [{"id": "caf" + chr(0xFFFD)}]})

    def test_the_status_shows_a_tab_trimmed_as_on_windows(self) -> None:
        # Pass 17: the Unix status showed " agy " where Windows and the launch show "agy"; a blank tab is "fleet".
        manifest = self.manifest()
        manifest["Jobs"][0]["Tab"] = " agy "
        manifest["Jobs"][1]["Tab"] = "   "
        tabs = [row["Configured"]["Tab"] for row in af.status_snapshot(manifest, self.install)["Jobs"]]
        self.assertEqual(tabs[:2], ["agy", "fleet"])
        # Pass 18: 0 and false showed as "fleet", where Windows shows 0 and False; only a missing or blank tab is "fleet"
        manifest["Jobs"][0]["Tab"] = 0
        manifest["Jobs"][1]["Tab"] = False
        manifest["Jobs"][2].pop("Tab", None)
        tabs = [row["Configured"]["Tab"] for row in af.status_snapshot(manifest, self.install)["Jobs"]]
        self.assertEqual(tabs, [0, False, "fleet"])

    def test_the_status_keeps_a_tab_that_only_bare_strip_would_empty(self) -> None:
        # Pass 21: strip() removed U+001C, so the status showed fleet for a tab that Windows shows as it is.
        manifest = self.manifest()
        manifest["Jobs"][0]["Tab"] = chr(0x1C)
        manifest["Jobs"][1]["Tab"] = chr(0x1D) + "agy" + chr(0xA0)
        manifest["Jobs"][2]["Tab"] = chr(0xA0) + chr(0x3000)
        tabs = [row["Configured"]["Tab"] for row in af.status_snapshot(manifest, self.install)["Jobs"]]
        self.assertEqual(tabs, [chr(0x1C), chr(0x1D) + "agy", "fleet"])

    def test_a_status_that_cannot_be_collected_is_unavailable_in_every_view(self) -> None:
        # Diogenes F1: the README says -Status exits 2 with one line, or one failure document with --json. Only a ValueError did.
        manifest = self.manifest()
        errors = [ValueError("a job list"), RuntimeError("a tool"), OSError("the disk"), subprocess.TimeoutExpired(["tmux"], 3), subprocess.CalledProcessError(1, ["tmux"])]
        for error in errors:
            message = str(error)
            for extra in (("--status",), ("--status", "--json"), ("--status", "--watch", "--max-iterations", "1")):
                with self.subTest(error=type(error).__name__, extra=extra), mock.patch.object(af, "status_snapshot", side_effect=error):
                    code, out, err = self.run_main(self.main_args(manifest, *extra))
                    if "--json" in extra:
                        self.assert_status_failure_document(code, out, err, message)
                    else:
                        self.assertEqual((code, out, err), (2, "", f"Fleet status unavailable: {message}\n"))
        # a bug keeps its traceback, in every view
        for error in (RecursionError("deep"), NotImplementedError("later")):
            for extra in (("--status",), ("--status", "--json")):
                with self.subTest(bug=type(error).__name__, extra=extra), mock.patch.object(af, "status_snapshot", side_effect=error):
                    with self.assertRaises(type(error)):
                        self.run_main(self.main_args(manifest, *extra))

    def test_an_update_that_times_out_is_one_line_and_a_bug_keeps_its_traceback(self) -> None:
        # Pass 14: gh api that took over 20 seconds raised TimeoutExpired, which the one-line boundary did not catch.
        manifest = self.manifest()
        manifest["UpdateTransport"] = "gh"
        timeout = subprocess.TimeoutExpired(["gh", "api"], 20)
        with mock.patch.object(af.subprocess, "check_output", side_effect=timeout):
            code, out, err = self.run_main(self.main_args(manifest, "--update"))
        self.assertEqual((code, out, err), (1, "", f"{timeout}\n"))
        for error in (RecursionError("deep"), NotImplementedError("later")):
            with self.subTest(bug=type(error).__name__), mock.patch.object(af.subprocess, "check_output", side_effect=error):
                with self.assertRaises(type(error)):
                    self.run_main(self.main_args(manifest, "--update"))

    def test_the_status_views_print_a_job_without_a_client_or_with_a_tab_that_is_no_text(self) -> None:
        # Pass 14: --status --watch raised TypeError for a job with no Client or a Tab that is no string. Plain --status printed "None".
        manifest = self.manifest()
        del manifest["Jobs"][0]["Client"]
        manifest["Jobs"][1]["Client"] = 7
        manifest["Jobs"][1]["Tab"] = ["a", "b"]
        manifest["Jobs"][2]["Tab"] = 5
        watch_rows = af.format_status_watch(af.status_snapshot(manifest, self.install)).splitlines()[2:5]
        self.assertEqual(watch_rows[0].split()[:3], ["fleet", "job-1", "-"])
        self.assertTrue(watch_rows[1].startswith("['a', 'b']"), watch_rows[1])
        self.assertEqual(watch_rows[1][22:34].strip(), "7")
        self.assertEqual(watch_rows[2].split()[:3], ["5", "job-3", "Antigravity"])
        code, out, err = self.run_main(self.main_args(manifest, "--status"))
        self.assertEqual((code, err), (0, ""))
        lines = out.splitlines()
        self.assertEqual(lines[0].split(" | ")[0], "fleet / job-1: -")
        self.assertEqual(lines[1].split(" | ")[0], "['a', 'b'] / job-2: 7")
        self.assertEqual(lines[2].split(" | ")[0], "5 / job-3: Antigravity")

    def test_stopping_the_status_watch_with_ctrl_c_ends_quietly(self) -> None:
        # Pass 14 sweep: Ctrl-C ended --status --watch in a KeyboardInterrupt traceback. Windows ends on Q.
        with mock.patch.object(af.time, "sleep", side_effect=KeyboardInterrupt):
            code, out, err = self.run_main(self.main_args(self.manifest(), "--status", "--watch"))
        self.assertEqual((code, err), (0, ""))
        self.assertEqual(out.count("Agent Fleet status"), 1)

    def test_clean_worktree_takes_the_base_ref_in_any_spelling_that_argparse_reads(self) -> None:
        # Pass 14: only the exact word --base-ref counted as given, so --base-ref=NAME and --base NAME were dropped, and the
        # worktree was cleaned against the default branch instead of the base that the person named.
        adhoc = self.work / "adhoc"
        af.new_worktree(str(self.repo), str(adhoc), base_ref="HEAD", branch="feat/base-ref")
        path = self.write_manifest(self.manifest())
        base = ["--manifest", str(path), "--install-root", str(self.install), "--clean-worktree", str(adhoc), "--dry-run"]
        for words in (["--base-ref", "no-such-ref"], ["--base-ref=no-such-ref"], ["--base", "no-such-ref"], ["--base=no-such-ref"]):
            with self.subTest(words=words):
                code, out, err = self.run_main([*base, *words])
                self.assertEqual((code, out, err), (1, "", "Base ref not found: no-such-ref\n"))
        # no base ref is no merge target that is asked for, and a base ref that exists is used
        self.assertEqual(json.loads(self.run_main(base)[1])["Result"], "dry-run")
        code, out, _ = self.run_main([*base, "--base-ref=main"])
        self.assertEqual((code, json.loads(out)["MergedInto"]), (0, "main"))
        # the other commands keep "main" as the default base
        with mock.patch.object(af, "new_worktree", return_value={"Result": "created"}) as created:
            self.run_main(["--manifest", str(path), "--install-root", str(self.install), "--new-worktree", str(self.work / "n"), "--repository", str(self.repo)])
            self.assertEqual(created.call_args.kwargs["base_ref"], "main")
            self.run_main(["--manifest", str(path), "--install-root", str(self.install), "--new-worktree", str(self.work / "n"), "--repository", str(self.repo), "--base-ref=dev"])
            self.assertEqual(created.call_args.kwargs["base_ref"], "dev")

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
            # set-option and show-options take a pane, where "=fleet-a" fails with "no such session"
            exact = "=fleet-a:" if command[1] in ("show-options", "set-option") else "=fleet-a"
            self.assertEqual(command[command.index("-t") + 1], exact, command)

    def test_every_window_and_pane_target_of_a_plan_names_the_session_or_an_id_that_tmux_gives(self) -> None:
        # P5-1: a window or pane that the plan opens is named by the ID that tmux printed for it, never by a position,
        # which base-index, pane-base-index and a window that ended all move.
        manifest = self.manifest()
        manifest["Jobs"][1]["Tab"] = "second"
        manifest["Jobs"][2]["Tab"] = "second"
        session = af.tmux_session_name(self.install, "single")
        commands = af.build_launch_plan(manifest, self.install)["Sessions"][0]["TmuxCommands"]
        self.assertEqual([c[0] for c in commands].count("new-window"), 1)
        targets = [c[c.index("-t") + 1] for c in commands if c[0] != "new-session"]
        self.assertEqual(len(targets), len(commands) - 1)
        for command in commands:
            if command[0] != "select-layout":
                self.assertEqual(command[command.index("-F") + 1], "#{window_id} #{pane_id}", command)
                self.assertIn("-P", command)
        self.assertEqual(targets, [f"={session}:", "{pane:job-2}", "{window:job-2}"])
        self.assertFalse([t for t in targets if re.search(r":[0-9]|\.[0-9]", t)], targets)
        self.assertEqual(commands[0][commands[0].index("-s") + 1], session)  # -s is a name, not a target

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

    @unittest.skipUnless(hasattr(os, "mkfifo"), "a named pipe needs a Unix file system")
    def test_a_launch_preferences_file_that_is_not_a_regular_file_is_refused_and_does_not_block(self) -> None:
        path = self.prefs_path()
        path.parent.mkdir(parents=True, exist_ok=True)
        os.mkfifo(path)
        outcome: list = []

        def read() -> None:
            try:
                outcome.append(af.read_launch_preferences(path))
            except ValueError as exc:
                outcome.append(str(exc))

        reader = threading.Thread(target=read, daemon=True)
        reader.start()
        reader.join(5)
        if reader.is_alive():
            # a writer lets a blocked read end, so that a failing run does not leave its thread behind
            os.close(os.open(path, os.O_WRONLY | os.O_NONBLOCK))
            reader.join(5)
            self.fail("the read of a named pipe blocked")
        self.assertEqual(outcome, [fleet_message("pref.problem", reason=fleet_message("pref.read"), path=path)])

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
            self.assert_one_line_failures(manifest, message)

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
            code, out, err = self.run_main(self.main_args(self.manifest()))
        self.assertEqual((code, out, err), (0, "", fleet_message("N2") + "\n"))
        tmux.assert_not_called()
        # a remembered ollama is a service, so that choice stands
        self.save_prefs({"job-1": False, "job-2": False, "job-3": False}, ollama=True, dont_ask=True)
        selector = mock.Mock()
        outcome = af.run_launch_selection(self.manifest(), self.install, interactive=True, selector=selector)
        self.assertEqual(outcome["Reason"], "remembered")
        selector.assert_not_called()

    def test_a_session_of_an_older_fleet_says_that_its_jobs_cannot_be_told(self) -> None:
        line = fleet_message("N7", session="fleet-a")
        calls, out = self.run_launch_tmux(True, None, before_attach=lambda: "note", tty=True, code=1)
        self.assertEqual(out, line + "\n")
        self.assertNotIn("already running without", out)
        self.assertEqual(calls[-1][4:], [";", "display-message", "-d", "10000", "--", f"{line} note"])
        # a JobWindows session holds the one job that its name says
        _, out = self.run_launch_tmux(True, None, layout="JobWindows")
        self.assertNotIn("older Fleet", out)
        # a session that records its jobs is not an older Fleet
        _, out = self.run_launch_tmux(True, "job-1,job-3")
        self.assertNotIn("older Fleet", out)

    def test_a_session_that_holds_a_job_that_the_manifest_no_longer_lists_gets_nothing_added(self) -> None:
        # The record holds job IDs only, so a renamed job cannot be told from a new one: Fleet adds nothing and says why.
        line = fleet_message("N10", session="fleet-a", ids="job-9, job-8")
        calls, out = self.run_launch_tmux(True, "job-1,job-9,job-8", before_attach=lambda: "note", tty=True, code=1)
        self.assertEqual(out, line + "\n")
        self.assertEqual(self.opening_steps(calls), [])
        self.assertEqual(calls[-1][4:], [";", "display-message", "-d", "10000", "--", f"{line} note"])
        # with nothing to add, a job that is gone is no problem
        _, out = self.run_launch_tmux(True, "job-1,job-3,job-9")
        self.assertEqual(out, "tmux session ready: fleet-a (attach with: tmux attach -t fleet-a)\n")

    # parity batch: launch preferences

    def test_launch_preference_cases_follow_the_shared_fixture(self) -> None:
        cases = json.loads((SHARED_TESTS / "launch-preferences-cases.json").read_text(encoding="utf-8"))["cases"]
        self.assertGreater(len(cases), 20)
        self.install.mkdir(parents=True)
        for case in cases:
            with self.subTest(case["name"]):
                self.prefs_path().write_bytes(bytes.fromhex(case["hex"]) if "hex" in case else case["text"].encode("utf-8"))
                summary = af.launch_summary(self.manifest(), self.install)
                if "reason" in case:
                    expected = fleet_message("pref.problem", reason=fleet_message("pref." + case["reason"]), path=self.prefs_path())
                    self.assertEqual(summary["Problem"], expected)
                    with self.assertRaises(ValueError) as caught:
                        af.read_launch_preferences(self.prefs_path())
                    self.assertEqual(str(caught.exception), expected)
                    # an invalid file launches every job
                    self.assertEqual((summary["Selection"], summary["SelectedJobs"]), ("default", ["job-1", "job-2", "job-3"]))
                    self.assertEqual(af.format_launch_problem(summary), [fleet_message("status.problem", Problem=expected)])
                else:
                    expect = case["expect"]
                    prefs = af.read_launch_preferences(self.prefs_path())
                    self.assertEqual(summary["Problem"], "")
                    self.assertEqual((prefs["DontAskAgain"], prefs["Jobs"], prefs["Services"]["Ollama"]), (expect["DontAskAgain"], expect["Jobs"], expect["Ollama"]))

    def test_the_depth_of_a_json_value_counts_its_objects_and_arrays(self) -> None:
        # Pass 13: Python read a file nested 1000 levels and Windows refused it past 64, against a comment that said they agree.
        self.assertEqual([af.json_depth(v) for v in (1, "x", None, [], {}, [1], {"a": 1}, [[]], {"a": [{"b": []}]}, [[], [[[]]]], {"a": 1, "b": [1, {}]})], [0, 0, 0, 1, 1, 1, 1, 2, 4, 4, 3])
        self.assertEqual(af.LAUNCH_PREFS_MAX_DEPTH, 64)
        # between the limit and what Python's parser reads, and past it, the file is invalid in the same words
        self.install.mkdir(parents=True)
        for levels, valid in ((63, True), (64, False), (200, False), (100000, False)):
            with self.subTest(levels=levels):
                self.prefs_path().write_text('{"SchemaVersion":1,"x":' + "[" * levels + "]" * levels + "}", encoding="utf-8")
                if valid:
                    self.assertEqual(af.read_launch_preferences(self.prefs_path())["SchemaVersion"], 1)
                else:
                    with self.assertRaisesRegex(ValueError, "is not valid JSON"):
                        af.read_launch_preferences(self.prefs_path())

    def test_a_file_with_a_byte_order_mark_is_honored(self) -> None:
        self.install.mkdir(parents=True)
        self.prefs_path().write_bytes(b"\xef\xbb\xbf" + b'{"SchemaVersion":1,"Jobs":{"job-1":false},"DontAskAgain":true}')
        summary = af.launch_summary(self.manifest(), self.install)
        self.assertEqual((summary["Problem"], summary["SkippedJobs"], summary["DontAskAgain"]), ("", ["job-1"], True))
        selector = mock.Mock()
        outcome = af.run_launch_selection(self.manifest(), self.install, interactive=True, selector=selector)
        self.assertEqual(outcome["Reason"], "remembered")
        selector.assert_not_called()

    def test_a_preferences_path_that_is_a_directory_is_a_read_problem(self) -> None:
        self.prefs_path().mkdir(parents=True)
        summary = af.launch_summary(self.manifest(), self.install)
        self.assertEqual(summary["Problem"], fleet_message("pref.problem", reason=fleet_message("pref.read"), path=self.prefs_path()))
        self.assertEqual((summary["Selection"], summary["SelectedJobs"]), ("default", ["job-1", "job-2", "job-3"]))

    # parity batch: the job list is checked before anything is read or asked

    def assert_one_line_failures(self, manifest: dict, message: str) -> None:
        """-PrintPlan fails as a full launch does, and -Status as on Windows, with no traceback."""
        for extra in (("--print-plan",), ("--status",), ("--status", "--json"), ("--status", "--watch", "--max-iterations", "1")):
            code, out, err = self.run_main(self.main_args(manifest, *extra))
            if extra == ("--status", "--json"):
                self.assert_status_failure_document(code, out, err, message)
                continue
            expected = (2, f"Fleet status unavailable: {message}\n") if extra[0] == "--status" else (1, message + "\n")
            self.assertEqual((code, out, err), (expected[0], "", expected[1]), extra)

    def assert_status_failure_document(self, code: int, out: str, err: str, message: str) -> None:
        """--status --json prints the failure document of Start-Fleet.ps1 on stdout: same fields and values, exit 2."""
        self.assertEqual((code, err), (2, ""))
        document = json.loads(out)
        self.assertEqual(list(document), ["SchemaVersion", "CollectionStartedAtUtc", "CollectionFinishedAtUtc", "Result", "Jobs", "Diagnostics", "ExitCode"])
        self.assertEqual((document["SchemaVersion"], document["Result"], document["Jobs"], document["ExitCode"]), (2, "unavailable", [], 2))
        self.assertEqual(document["Diagnostics"], [{"Code": "status-unavailable", "Message": message, "Path": str(self.install)}])
        for field in ("CollectionStartedAtUtc", "CollectionFinishedAtUtc"):
            self.assertRegex(document[field], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{7}Z$")
        self.assertLessEqual(document["CollectionStartedAtUtc"], document["CollectionFinishedAtUtc"])

    def test_a_job_list_that_cannot_launch_is_refused_before_anything_is_asked(self) -> None:
        def entry(number: int, **changes: object) -> dict:
            return {"Id": f"job-{number}", "Client": "Codex", "Directory": str(self.worktrees[0]), **changes}

        bad_id = "Every Jobs entry needs an explicit lowercase ASCII ID of 1 to 32 filename-safe characters."
        count = "Configure 1 to 16 Jobs entries."
        cases = [
            ([], count),
            ([entry(i) for i in range(1, 18)], count),
            ([entry(1), "job-2"], "Each Jobs entry must be an object."),
            ([entry(1), entry(2, Id="Bad_ID")], bad_id),
            ([entry(1), entry(2, Id="BAD")], bad_id),
            ([entry(1), entry(2, Id="job-2\n")], bad_id),  # D-5: $ would accept an ID that ends with a newline
            ([entry(1), entry(1)], "The Jobs ID is duplicated: job-1"),
            ([entry(1, Id="BAD"), "x"], bad_id),  # the first entry in manifest order that fails names the error
        ]
        for jobs, message in cases:
            with self.subTest(message=message, jobs=len(jobs)):
                manifest = self.manifest()
                manifest["Jobs"] = jobs
                spy = mock.Mock()
                with self.assertRaises(ValueError) as caught:
                    af.run_launch_selection(manifest, self.install, interactive=True, selector=spy)
                self.assertEqual(str(caught.exception), message)
                spy.assert_not_called()
                self.assertFalse(self.prefs_path().exists())
                self.assert_one_line_failures(manifest, message)
                for interactive, extra in ((False, []), (True, []), (True, ["--select"]), (False, ["--select"])):
                    with mock.patch.object(af, "is_interactive_session", return_value=interactive), \
                            mock.patch.object(af, "prompt_launch_selection") as prompt, \
                            mock.patch.object(af, "launch_tmux") as tmux, mock.patch.object(af, "start_ollama_server") as ollama:
                        code, out, err = self.run_main(self.main_args(manifest, *extra))
                    self.assertEqual((code, out, err), (1, "", message + "\n"), (interactive, extra))
                    for spy_call in (prompt, tmux, ollama):
                        spy_call.assert_not_called()
                    self.assertFalse(self.prefs_path().exists())

    def test_force_select_opens_a_stale_remembered_choice_unchecked(self) -> None:
        self.save_prefs({"job-1": False, "job-2": False, "job-3": False}, dont_ask=True)
        seen: list = []
        af.run_launch_selection(self.manifest(), self.install, force_select=True, interactive=True, selector=lambda model: seen.append(model) or None)
        self.assertFalse(seen[0]["DontAskAgain"])

    # parity batch: selector text

    def test_the_selector_model_has_a_title_and_trimmed_tabs(self) -> None:
        manifest = self.manifest()
        manifest["Jobs"][2]["Tab"] = " agy "
        for profile, title in (("work", "Agent Fleet (work)"), ("", "Agent Fleet")):
            seen: list = []
            af.run_launch_selection(manifest, self.install, profile=profile, interactive=True, selector=lambda model: seen.append(model) or None)
            self.assertEqual(seen[0]["Title"], title)
            self.assertEqual([j["Tab"] for j in seen[0]["Jobs"]], ["fleet", "fleet", "agy"])

    def test_the_prompt_shows_title_tab_and_the_way_back(self) -> None:
        model = self.model()
        model["Title"] = "Agent Fleet (work)"
        model["Jobs"].append({"Id": "job-3", "Client": "Antigravity", "Tab": " agy ", "Checked": True})
        _, shown = self.prompt(["q"], model)
        lines = shown.splitlines()
        self.assertEqual(lines[:2], ["Agent Fleet (work)", "Choose what Agent Fleet starts."])
        self.assertIn("  1. [x] job-1 (Codex)", lines)
        self.assertIn("  3. [x] job-3 (Antigravity), tab agy", lines)
        remember = lines.index("  5. [ ] Do not ask again (remember my choices)")
        self.assertEqual(lines[remember + 1], "     Run agent-fleet --select to show this prompt again.")
        self.assertEqual(self.prompt(["q"])[1].splitlines()[0], "Agent Fleet")

    # parity batch: status lines

    def test_status_lines_follow_the_shared_fixture(self) -> None:
        def launch_line(selection: str, dont_ask: bool, selected: list, skipped: list) -> str:
            return af.format_launch_line({"Selection": selection, "DontAskAgain": dont_ask, "SelectedJobs": selected, "SkippedJobs": skipped})

        self.assertEqual(
            launch_line("saved", True, [], ["job-1"]),
            fleet_message("status.launch", Selection="saved", remembered=", remembered", selected="no jobs", skipped="; skipped: job-1"),
        )
        self.assertEqual(launch_line("saved", True, [], ["job-1"]), "Launch selection (saved, remembered): no jobs; skipped: job-1")
        self.assertEqual(
            launch_line("default", False, ["job-1", "job-2"], []),
            fleet_message("status.launch", Selection="default", remembered="", selected="job-1, job-2", skipped=""),
        )
        self.assertEqual(launch_line("default", False, ["job-1", "job-2"], []), "Launch selection (default): job-1, job-2")

        def ollama_line(host: str | None) -> str:
            state = "unavailable" if not host else "not-running"
            return af.format_ollama_line({"Services": {"Ollama": {"State": state, "Host": host}}})

        self.assertEqual(ollama_line(None), fleet_message("status.ollama", State="unavailable", hostSuffix=""))
        self.assertEqual(ollama_line(""), "ollama serve: unavailable")
        self.assertEqual(ollama_line("127.0.0.1:11434"), fleet_message("status.ollama", State="not-running", hostSuffix=" (127.0.0.1:11434)"))
        self.assertEqual(ollama_line("127.0.0.1:11434"), "ollama serve: not-running (127.0.0.1:11434)")
        # a broken OllamaEnv names no address, and the text and the watch view show none
        manifest = self.manifest()
        manifest["OllamaEnv"] = {"A=B": "x"}
        _, out, _ = self.run_main(self.main_args(manifest, "--status"))
        self.assertEqual(out.splitlines()[-1], "ollama serve: disabled")
        self.assertEqual(af.format_status_watch(af.status_snapshot(manifest, self.install)).splitlines()[-1], "ollama serve: disabled")

    # parity batch: jobs that share a directory

    def test_jobs_that_share_a_directory_are_refused_by_text_when_one_is_not_selected(self) -> None:
        manifest = self.manifest()
        manifest["Jobs"][1]["Directory"] = str(self.worktrees[0]) + os.sep + "."  # another spelling of the first directory
        expected = fleet_message("N8", a="job-1", b="job-2", dir=os.path.normpath(str(self.worktrees[0])))
        self.assertEqual(expected, f"Jobs job-1 and job-2 use the same worktree: {os.path.normpath(str(self.worktrees[0]))}")
        for selected in (["job-1"], ["job-2"], ["job-1", "job-3"], ["job-3"]):
            with mock.patch.object(af.subprocess, "run", side_effect=AssertionError("Git ran")):
                with self.assertRaises(ValueError, msg=selected) as caught:
                    af.validate_manifest(manifest, job_ids=selected)
            self.assertEqual(str(caught.exception), expected)
        # two selected jobs keep the check by Git
        with self.assertRaisesRegex(ValueError, "Jobs must identify distinct Git worktrees."):
            af.validate_manifest(manifest, job_ids=["job-1", "job-2"])
        # distinct directories pass
        _, definitions = af.validate_manifest(self.manifest(), job_ids=["job-1"])
        self.assertEqual([d["Id"] for d in definitions], ["job-1"])

    def test_a_directory_with_a_nul_blocks_nothing_when_its_job_is_skipped_and_is_refused_when_selected(self) -> None:
        # Two skipped jobs that name one directory with a NUL are not compared, as on Windows, where GetFullPath refuses the NUL.
        manifest = self.manifest()
        nul_directory = str(self.root / "a") + "\x00b"
        manifest["Jobs"][1]["Directory"] = nul_directory
        manifest["Jobs"][2]["Directory"] = nul_directory
        _, definitions = af.validate_manifest(manifest, job_ids=["job-1"])
        self.assertEqual([d["Id"] for d in definitions], ["job-1"])
        for selected in (["job-2"], ["job-1", "job-3"]):
            with self.assertRaises(ValueError, msg=selected) as caught:
                af.validate_manifest(manifest, job_ids=selected)
            self.assertEqual(str(caught.exception), fleet_message("N9", id=selected[-1]))
        # The NUL line is the answer whatever else is wrong with the directory: a semicolon, or a path that is not absolute.
        for mixed in (str(self.root / "semi;worktree") + "\x00x", "relative\x00worktree", "relative;\x00worktree"):
            manifest = self.manifest()
            manifest["Jobs"][0]["Directory"] = mixed
            with self.assertRaises(ValueError, msg=mixed) as caught:
                af.validate_manifest(manifest, job_ids=["job-1"])
            self.assertEqual(str(caught.exception), fleet_message("N9", id="job-1"))

    # the Unix updater and the protocols of release.json

    def run_update(self, release_text: str, installed: str = "1.0.0") -> tuple[dict, Path]:
        """run_self_update against a mocked source: the commit, the release text, and a script. Returns the result and the install root."""
        install = Path(tempfile.mkdtemp(dir=self.root))
        (install / "installation.json").write_text(json.dumps({"ReleaseVersion": installed}), encoding="utf-8")
        head = "a" * 40

        def fetch(url: str, accept: str = "") -> str:
            if url.endswith("/commits/main"):
                return json.dumps({"sha": head})
            if "/release.json?" in url:
                return release_text
            if "/unix/agent_fleet.py?" in url:
                return "# the new script\n"
            raise AssertionError(url)

        with mock.patch.object(af, "fetch_text", side_effect=fetch):
            return af.run_self_update(install, {"UpdateRepo": "owner/repo"}), install

    def test_the_unix_updater_takes_the_release_json_of_this_repository(self) -> None:
        release_path = Path(__file__).resolve().parent.parent / "release.json"
        release_text = release_path.read_text(encoding="utf-8")
        release = json.loads(release_text)
        self.assertIn(release["Protocol"], (2, 3))
        result, install = self.run_update(release_text)
        self.assertEqual(result, {"Result": "updated", "Version": release["Version"], "SourceCommit": "a" * 40})
        self.assertEqual((install / "agent_fleet.py").read_text(encoding="utf-8"), "# the new script\n")
        self.assertEqual(json.loads((install / "installation.json").read_text(encoding="utf-8"))["ReleaseVersion"], release["Version"])
        # the version that is installed, in the current form of VERSION_RE, is current
        self.assertEqual(self.run_update(release_text, installed=release["Version"])[0], {"Result": "current", "Version": release["Version"]})

    def test_the_unix_updater_takes_protocols_2_and_3_only(self) -> None:
        for protocol, accepted in ((2, True), (3, True), (1, False), (4, False), (2.0, False), (True, False), ("3", False), (None, False)):
            with self.subTest(protocol=protocol):
                text = json.dumps({"Protocol": protocol, "Version": "9.0.0", "Files": {}})
                if accepted:
                    self.assertEqual(self.run_update(text)[0]["Result"], "updated")
                else:
                    with self.assertRaisesRegex(RuntimeError, "The Fleet release metadata is invalid."):
                        self.run_update(text)

    def test_json_nested_too_deeply_is_not_a_traceback(self) -> None:
        # json.loads raises RecursionError beyond about 1000 levels, and main re-raises that as a bug.
        deep = "[" * 100000 + "]" * 100000
        # the Claude client's list of sessions is unavailable, as on Windows
        completed = subprocess.CompletedProcess([], 0, deep, "")
        with mock.patch.object(af.subprocess, "run", return_value=completed):
            self.assertEqual(af.claude_sessions(str(self.cli)), {"State": "unavailable", "Sessions": []})
        # the update reads the release metadata, the commit and the receipt
        with self.assertRaisesRegex(RuntimeError, "The Fleet release metadata is invalid."):
            self.run_update(deep)
        install = Path(tempfile.mkdtemp(dir=self.root))
        with mock.patch.object(af, "fetch_text", return_value=deep):
            (install / "installation.json").write_text(json.dumps({"ReleaseVersion": "1.0.0"}), encoding="utf-8")
            with self.assertRaisesRegex(RuntimeError, "The Fleet source commit is invalid."):
                af.run_self_update(install, {"UpdateRepo": "owner/repo"})
            (install / "installation.json").write_text(deep, encoding="utf-8")
            with self.assertRaisesRegex(RuntimeError, "The Fleet installation receipt is invalid."):
                af.run_self_update(install, {"UpdateRepo": "owner/repo"})

    def test_update_json_that_is_not_an_object_is_one_line(self) -> None:
        # A list or a string has no .get, so the update ended in an AttributeError traceback.
        install = Path(tempfile.mkdtemp(dir=self.root))
        (install / "installation.json").write_text(json.dumps({"ReleaseVersion": "1.0.0"}), encoding="utf-8")
        for text in ("[]", '"sha"', "1", "null"):
            with self.subTest(text=text):
                with mock.patch.object(af, "fetch_text", return_value=text):
                    with self.assertRaisesRegex(RuntimeError, "The Fleet source commit is invalid."):
                        af.run_self_update(install, {"UpdateRepo": "owner/repo"})
                with self.assertRaisesRegex(RuntimeError, "The Fleet release metadata is invalid."):
                    self.run_update(text)
        (install / "installation.json").write_text("[]", encoding="utf-8")
        with self.assertRaisesRegex(RuntimeError, "The Fleet installation receipt is invalid."):
            af.run_self_update(install, {"UpdateRepo": "owner/repo"})

    # parity batch: tmux sessions

    def test_a_session_that_only_open_tab_created_holds_no_job(self) -> None:
        self.assertEqual(af.FLEET_JOBS_OPTION, "@agent_fleet_jobs")
        with mock.patch.object(af.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "-\n", "")):
            self.assertEqual(af.tmux_session_jobs("fleet-a"), [])
        # a later launch opens every selected job in it, and records them
        calls, out = self.run_launch_tmux(True, "-")
        self.assertEqual(self.opening_steps(calls), ["new-window", "split-window", "select-layout"])
        self.assertEqual(calls[-1][-1], "job-1,job-3")
        self.assertNotIn("already running without", out)
        self.assertNotIn("older Fleet", out)
        # a session of Fleet's own records its jobs
        calls, _ = self.run_launch_tmux(False, None)
        self.assertEqual(calls[-1][-1], "job-1,job-3")
        # every job of that session is absent in the status
        real_run = subprocess.run

        def fake_run(cmd: list, **kwargs: object) -> subprocess.CompletedProcess:
            if cmd[0] != "tmux":
                return real_run(cmd, **kwargs)
            return subprocess.CompletedProcess(cmd, 0, "-\n" if cmd[1] == "show-options" else "", "")

        with mock.patch.object(af.shutil, "which", return_value="/usr/bin/tmux"), mock.patch.object(af.subprocess, "run", side_effect=fake_run):
            rows = af.status_snapshot(self.manifest(), self.install)["Jobs"]
        self.assertEqual([row["Session"]["State"] for row in rows], ["absent"] * 3)

    def test_open_tab_records_no_job_for_the_session_that_it_creates(self) -> None:
        manifest = self.manifest()
        manifest["Antigravity"] = str(self.cli)
        manifest_path = self.write_manifest(manifest)
        real_run = subprocess.run
        session = af.tmux_session_name(self.install, "single")

        def run_open_tab(existing: bool) -> list:
            calls: list = []

            def fake_run(cmd: list, **kwargs: object) -> subprocess.CompletedProcess:
                if cmd[0] != "tmux":
                    return real_run(cmd, **kwargs)
                calls.append(cmd)
                return subprocess.CompletedProcess(cmd, 0, "", "")

            with mock.patch.object(af.shutil, "which", return_value="/usr/bin/tmux"), \
                    mock.patch.object(af, "tmux_has_session", return_value=existing), \
                    mock.patch.object(af.subprocess, "run", side_effect=fake_run):
                af.open_tab(manifest, self.install, "Antigravity", directory=str(self.repo), manifest_path=manifest_path)
            return calls

        calls = run_open_tab(False)
        self.assertEqual([c[1] for c in calls], ["new-session", "set-option"])
        self.assertEqual(calls[1], ["tmux", "set-option", "-t", "=" + session + ":", "@agent_fleet_jobs", "-"])
        self.assertEqual(run_open_tab(True)[0][:4], ["tmux", "new-window", "-t", "=" + session + ":"])
        self.assertEqual([c[1] for c in run_open_tab(True)], ["new-window"])

    # parity batch: the choice cannot be saved

    def test_a_choice_that_cannot_be_saved_gives_the_shared_message(self) -> None:
        choice = {"Jobs": {"job-1": True, "job-2": True, "job-3": True}, "Ollama": False, "DontAskAgain": False}
        with mock.patch.object(af, "is_interactive_session", return_value=True), \
                mock.patch.object(af, "prompt_launch_selection", return_value=choice), \
                mock.patch.object(af, "write_launch_preferences", side_effect=OSError("x")), \
                mock.patch.object(af, "launch_tmux") as tmux:
            code, out, err = self.run_main(self.main_args(self.manifest()))
        self.assertEqual((code, out, err), (1, "", fleet_message("N4", error="x") + "\n"))
        self.assertEqual(fleet_message("N4", error="x"), "Agent Fleet could not save your launch choice, so it started nothing: x")
        tmux.assert_not_called()

    # parity batch: ollama

    def ollama_manifest(self, port: int) -> dict:
        return {"Ollama": str(self.cli), "OllamaEnv": {"OLLAMA_HOST": f"127.0.0.1:{port}"}}

    def start_with(self, manifest: dict, answers: list, process: object, ready_timeout: float = 5.0, **kwargs: object) -> tuple:
        """Run start_ollama_server with a scripted probe, a fake process and a fake clock. Returns the result and the spawns."""
        spawned: list = []

        def popen(cmd: list, **options: object) -> object:
            spawned.append((cmd, options))
            return process

        with mock.patch.object(af, "tcp_listening", probe_script(answers)), mock.patch.object(af, "time", FakeClock()):
            result = af.start_ollama_server(manifest, self.work / "state", ready_timeout=ready_timeout, popen=popen, **kwargs)
        return result, spawned

    def test_ollama_messages_follow_the_shared_fixture(self) -> None:
        port = 4321
        addr = f"127.0.0.1:{port}"
        manifest = self.ollama_manifest(port)
        log = self.work / "state" / "ollama-serve.log"
        # plan and status: the order is not selected, OllamaEnv problem, port 0, probe
        self.assertEqual(af.ollama_state(manifest, False)["Message"], fleet_message("O1"))
        self.assertEqual(af.ollama_state({"OllamaEnv": "bad"}, False)["Message"], "ollama serve is not selected.")
        self.assertEqual(af.ollama_state({"OllamaEnv": {"OLLAMA_HOST": "127.0.0.1:0"}}, False)["Message"], fleet_message("O1"))
        with mock.patch.object(af, "tcp_listening", return_value=True):
            state = af.ollama_state(manifest, True)
        self.assertEqual((state["State"], state["Message"]), ("already-running", fleet_message("O2", addr=addr)))
        with mock.patch.object(af, "tcp_listening", return_value=False):
            state = af.ollama_state(manifest, True)
        self.assertEqual((state["State"], state["Message"]), ("not-running", fleet_message("O3", addr=addr)))
        # launch
        result, spawned = self.start_with(manifest, [True], FakeProcess())
        self.assertEqual((result["State"], result["Message"], spawned), ("already-running", fleet_message("O4", addr=addr), []))
        result, _ = self.start_with(manifest, [False, True], FakeProcess(wait_code=0))
        self.assertEqual((result["State"], result["Message"]), ("already-running", fleet_message("O5", addr=addr)))
        result, _ = self.start_with(manifest, [False, True], FakeProcess())
        self.assertEqual((result["State"], result["Message"]), ("started", fleet_message("O6", addr=addr)))
        result, _ = self.start_with(manifest, [False], FakeProcess(poll_code=7))
        self.assertEqual((result["State"], result["Message"]), ("unavailable", fleet_message("O7", code=7, addr=addr, log=log)))
        result, _ = self.start_with(manifest, [False], FakeProcess(), ready_timeout=5.0)
        self.assertEqual((result["State"], result["Message"]), ("started", fleet_message("O8", seconds=5, addr=addr, log=log)))
        self.assertEqual(fleet_message("O8", seconds=5, addr=addr, log=log), f"Started ollama serve, but it did not listen on {addr} within 5 seconds. See {log}.")

        def failing(cmd: list, **options: object) -> object:
            raise OSError("no spawn")

        with mock.patch.object(af, "tcp_listening", return_value=False):
            result = af.start_ollama_server(manifest, self.work / "state", popen=failing)
        self.assertEqual((result["State"], result["Message"]), ("unavailable", fleet_message("O9", error="no spawn")))
        # port 0 names the value as it was read, before trimming
        zero = {"Ollama": str(self.cli), "OllamaEnv": {"OLLAMA_HOST": " 127.0.0.1:0 "}}
        message = fleet_message("O10", raw=" 127.0.0.1:0 ")
        for result in (af.ollama_state(zero, True), af.start_ollama_server(zero, self.work / "state", popen=mock.Mock())):
            self.assertEqual((result["State"], result["Host"], result["Message"]), ("unavailable", "127.0.0.1:0", message))
        with mock.patch.dict(os.environ, {"OLLAMA_HOST": "[::1]:0"}):
            self.assertEqual(af.ollama_state({"Ollama": str(self.cli)}, True)["Message"], fleet_message("O10", raw="[::1]:0"))
        # OllamaEnv problems
        for env, key in (("bad", "O11"), (["A"], "O11"), ({"A=B": "x"}, "O12"), ({"": "x"}, "O12"), ({" ": "x"}, "O12"), ({"A": 1}, "O12"), ({"A\x00": "x"}, "O18"), ({"A": "x\x00y"}, "O18")):
            broken = {"Ollama": str(self.cli), "OllamaEnv": env}
            self.assertEqual(af.parse_ollama_env(broken)[1], fleet_message(key), repr(env))
            for result in (af.ollama_state(broken, True), af.start_ollama_server(broken, self.work / "state", popen=mock.Mock())):
                self.assertEqual((result["State"], result["Host"], result["Message"]), ("unavailable", None, fleet_message(key)), repr(env))
            self.assertEqual(af.find_ollama(broken)["Note"], fleet_message(key), repr(env))

    def test_ollama_search_messages_follow_the_shared_fixture(self) -> None:
        exe = self.work / "ollama"
        exe.write_text("x\n", encoding="utf-8")
        exe.chmod(0o755)
        normal = os.path.normpath(str(exe))
        # nothing found
        with mock.patch.object(af.shutil, "which", return_value=None):
            self.assertEqual(af.find_ollama({}), {"Path": None, "Source": None, "Note": fleet_message("O13")})
            with mock.patch.object(af, "tcp_listening", return_value=False):
                state = af.ollama_state({}, True)
        self.assertEqual((state["State"], state["Message"]), ("unavailable", fleet_message("O13")))
        self.assertEqual(fleet_message("O13"), "ollama was not found. Install Ollama, or set Ollama in manifest.json.")
        # a detected path is made absolute and must pass the path rule of the manifest field
        for name in ("caf\u00e9", "50%"):
            folder = self.work / name
            folder.mkdir()
            program = folder / "ollama"
            program.write_text("x\n", encoding="utf-8")
            program.chmod(0o755)
            with mock.patch.object(af.shutil, "which", return_value=str(program)):
                found = af.find_ollama({})
            self.assertEqual(found, {"Path": None, "Source": None, "Note": fleet_message("O14", path=os.path.abspath(str(program)))}, name)
        old = os.getcwd()
        os.chdir(self.work)
        self.addCleanup(os.chdir, old)
        with mock.patch.object(af.shutil, "which", return_value="ollama"):
            found = af.find_ollama({})
        self.assertEqual((found["Path"], found["Source"]), (os.path.abspath("ollama"), "detected"))
        self.assertTrue(os.path.isabs(found["Path"]))
        # a manifest path that breaks the rule has one note, and the manifest is still the source
        for bad in ("relative/ollama", "", 5, str(exe) + '"', str(exe) + "%x", str(exe) + "\u00e9"):
            self.assertEqual(af.find_ollama({"Ollama": bad}), {"Path": None, "Source": "manifest", "Note": fleet_message("O15")}, repr(bad))
        # a path that is missing or not a program names the normalized path
        gone = os.path.normpath(str(self.work / "nope"))
        self.assertEqual(af.find_ollama({"Ollama": str(self.work / "sub" / ".." / "nope")}), {"Path": None, "Source": "manifest", "Note": fleet_message("O16", path=gone)})
        with mock.patch.object(af.os, "access", return_value=False):  # no execute bit
            self.assertEqual(af.find_ollama({"Ollama": str(exe)}), {"Path": None, "Source": "manifest", "Note": fleet_message("O16", path=normal)})
        # the path is normalized
        self.assertEqual(af.find_ollama({"Ollama": str(self.work / "sub" / ".." / "ollama")}), {"Path": normal, "Source": "manifest", "Note": ""})

    def test_executable_is_the_search_result_in_every_state(self) -> None:
        exe = os.path.normpath(str(self.cli))
        popen = mock.Mock()
        with socket.socket() as server:
            server.bind(("127.0.0.1", 0))
            server.listen(64)
            manifest = self.ollama_manifest(server.getsockname()[1])
            self.assertEqual(af.start_ollama_server(manifest, self.work / "state", popen=popen)["Executable"], exe)
            popen.assert_not_called()
        zero = self.ollama_manifest(0)
        self.assertEqual(af.ollama_state(zero, True)["Executable"], exe)
        self.assertEqual(af.start_ollama_server(zero, self.work / "state", popen=popen)["Executable"], exe)

        def failing(cmd: list, **options: object) -> object:
            raise OSError("no spawn")

        with mock.patch.object(af, "tcp_listening", return_value=False):
            self.assertEqual(af.start_ollama_server(self.ollama_manifest(4321), self.work / "state", popen=failing)["Executable"], exe)
        # a search that finds nothing gives None
        missing = {"Ollama": str(self.work / "nope"), "OllamaEnv": {"OLLAMA_HOST": "127.0.0.1:0"}}
        self.assertIsNone(af.start_ollama_server(missing, self.work / "state", popen=popen)["Executable"])

    def test_a_server_that_replaces_the_one_fleet_started_is_already_running(self) -> None:
        manifest = self.ollama_manifest(4321)
        exe = os.path.normpath(str(self.cli))
        # Fleet's process exits within the settle time, so the server that answers is another one
        exited = FakeProcess(wait_code=0)
        result, _ = self.start_with(manifest, [False, True], exited, settle=10.0)
        self.assertEqual((result["State"], result["Listening"], result["Pid"], result["Executable"]), ("already-running", True, None, exe))
        self.assertEqual(exited.wait_timeouts, [10.0])
        # Fleet's process keeps running
        alive = FakeProcess(pid=77)
        result, _ = self.start_with(manifest, [False, True], alive, settle=0.2)
        self.assertEqual((result["State"], result["Listening"], result["Pid"], result["Executable"]), ("started", True, 77, exe))
        self.assertEqual(alive.wait_timeouts, [0.2])
        # the settle time is one second unless it is given
        default = FakeProcess()
        self.start_with(manifest, [False, True], default)
        self.assertEqual(default.wait_timeouts, [1.0])
        # without a successful probe the settle time is not used
        for process, state in ((FakeProcess(poll_code=1), "unavailable"), (FakeProcess(), "started")):
            result, _ = self.start_with(manifest, [False], process)
            self.assertEqual((result["State"], result["Listening"]), (state, False))
            self.assertEqual(process.wait_timeouts, [])

    # P5-2: Fleet's own server listened and then stopped

    def test_a_server_that_listened_and_stopped_with_no_other_server_is_unavailable(self) -> None:
        manifest = self.ollama_manifest(4321)
        exe = os.path.normpath(str(self.cli))
        addr = "127.0.0.1:4321"
        log = self.work / "state" / "ollama-serve.log"
        # The first probe finds nothing, the second answers (Fleet's own server), Fleet's process exits within the
        # settle time, and the third probe finds nothing: no other server listens.
        exited = FakeProcess(pid=77, wait_code=3)
        result, _ = self.start_with(manifest, [False, True, False], exited, settle=10.0)
        self.assertEqual(
            (result["State"], result["Listening"], result["Pid"], result["Executable"], result["Message"]),
            ("unavailable", False, 77, exe, fleet_message("O17", code=3, addr=addr, log=log)),
        )
        # another server that still listens keeps the old answer
        result, _ = self.start_with(manifest, [False, True, True], FakeProcess(wait_code=0), settle=10.0)
        self.assertEqual((result["State"], result["Message"]), ("already-running", fleet_message("O5", addr=addr)))

    # P5-4: the launch applies the choice that the selector returned

    def test_a_write_to_the_preferences_after_the_selector_does_not_change_what_opens(self) -> None:
        manifest = self.manifest()
        manifest["Ollama"] = str(self.cli)
        manifest["OllamaEnv"] = {"OLLAMA_HOST": "127.0.0.1:4321"}
        choice = {"Jobs": {"job-1": True, "job-2": False, "job-3": True}, "Ollama": False, "DontAskAgain": False}
        real_write = af.write_launch_preferences

        def write_then_another_command_writes(path: Path, selection: dict) -> None:
            real_write(path, selection)
            # another Fleet command saves a different choice before the launch reads anything
            real_write(path, {"Jobs": {"job-1": False, "job-2": True, "job-3": False}, "Ollama": True, "DontAskAgain": True})

        opened: list = []

        def fake_tmux(*args: object, **kwargs: object) -> int:
            opened.append(kwargs["job_ids"])
            kwargs["before_attach"]()
            return 0

        with mock.patch.object(af, "is_interactive_session", return_value=True), \
                mock.patch.object(af, "prompt_launch_selection", return_value=choice), \
                mock.patch.object(af, "write_launch_preferences", side_effect=write_then_another_command_writes), \
                mock.patch.object(af, "launch_tmux", side_effect=fake_tmux), mock.patch.object(af, "start_ollama_server") as ollama:
            code, _, _ = self.run_main(self.main_args(manifest))
        self.assertEqual(code, 0)
        self.assertEqual(opened, [["job-1", "job-3"]])
        ollama.assert_not_called()  # the choice has ollama off
        # with no selector, the saved file decides. Its choice has ollama on, so the service would start: it is replaced here.
        opened.clear()
        with mock.patch.object(af, "launch_tmux", side_effect=fake_tmux), \
                mock.patch.object(af, "start_ollama_server", return_value={"State": "started"}) as ollama:
            code, _, _ = self.run_main(self.main_args(manifest))
        self.assertEqual(code, 0)
        self.assertEqual(opened, [["job-2"]])
        ollama.assert_called_once()

    # D-F4: --open-tab refuses a value in one line

    def test_open_tab_refuses_a_value_in_one_line_without_a_traceback(self) -> None:
        manifest = self.manifest()
        cases = [
            (("--client", "Bogus", "--directory", str(self.worktrees[0])), "OpenTab client is unsupported: Bogus"),
            (("--client", "Codex", "--directory", str(self.work / "nope")), f"The directory is unavailable: {self.work / 'nope'}"),
            (("--client", "Codex", "--directory", str(self.worktrees[0]), "--tab-title", "x;"), "The --tab-title cannot contain a semicolon."),
        ]
        for extra, message in cases:
            with self.subTest(extra=extra):
                with mock.patch.object(af.subprocess, "run", side_effect=AssertionError("tmux must not run")):
                    code, out, err = self.run_main(self.main_args(manifest, "--open-tab", *extra))
                self.assertEqual((code, out, err), (1, "", message + chr(10)))

    # O-1 and O-2: what a pane command and a start directory are for tmux

    def test_a_pane_command_is_never_one_argument_and_a_start_directory_escapes_a_hash(self) -> None:
        manifest = self.manifest()
        manifest["Jobs"][0]["Args"] = []
        folder = self.work / "C#Projects"
        subprocess.run(["git", "-C", str(self.repo), "worktree", "add", "-q", "--detach", str(folder)], check=True)
        manifest["Jobs"][0]["Directory"] = str(folder)
        plan = af.build_launch_plan(manifest, self.install, job_ids=["job-1"])
        first = plan["Sessions"][0]["TmuxCommands"][0]
        self.assertEqual(first[first.index("-c") + 1], str(folder).replace("#", "##"))
        self.assertEqual(first[first.index("-c") + 2:], ["env", str(self.cli)])  # one argument would be read by a shell
        # a client path with an equals sign is not a variable assignment for env
        job = {"Executable": "/opt/a=b/client", "NativeArguments": [], "NativeEnv": None}
        with self.assertRaisesRegex(ValueError, "cannot contain '='"):
            af.build_pane_command(job)
        self.assertEqual(af.build_pane_command({**job, "NativeArguments": ["x"]}), ["/opt/a=b/client", "x"])
        # --open-tab escapes the title and the folder the same way
        manifest_path = self.write_manifest(self.manifest())
        result = af.open_tab(self.manifest(), self.install, "Antigravity", directory=str(folder), tab_title="feat#1", manifest_path=manifest_path, plan_only=True)
        command = result["TmuxCommand"]
        self.assertEqual((command[command.index("-n") + 1], command[command.index("-c") + 1]), ("feat##1", str(folder).replace("#", "##")))
        self.assertEqual(command[command.index("-c") + 2:], ["env", str(self.cli)])

    def test_a_release_version_is_ascii_digits_only(self) -> None:
        # \d matches a digit of any script, so "1\u0662.0.0" passed as a version until the expression named 0-9
        self.assertTrue(af.VERSION_RE.match("12.0.3"))
        for text in ("1\u0662.0.0", "1.0.0\n", "01.0.0", "1.0", "1.0.0.0"):
            self.assertIsNone(af.VERSION_RE.match(text), repr(text))

    def test_a_job_env_value_of_empty_is_removed_by_env_and_not_set(self) -> None:
        # D-1: "" removes the variable on every platform. env reads -u only before NAME=value, so the unsets come first.
        job = {"Executable": "/opt/client", "NativeArguments": ["x"], "NativeEnv": {"A": "1", "B": "", "C": "3", "D": ""}}
        self.assertEqual(af.build_pane_command(job), ["env", "-u", "B", "-u", "D", "A=1", "C=3", "/opt/client", "x"])
        self.assertEqual(af.build_pane_command({**job, "NativeEnv": {"B": ""}}), ["env", "-u", "B", "/opt/client", "x"])

    def test_the_server_starts_in_the_folder_of_the_program(self) -> None:
        _, spawned = self.start_with(self.ollama_manifest(4321), [False, True], FakeProcess())
        self.assertEqual(len(spawned), 1)
        self.assertEqual(spawned[0][0], [os.path.normpath(str(self.cli)), "serve"])
        self.assertEqual(spawned[0][1]["cwd"], os.path.dirname(os.path.normpath(str(self.cli))))

    def test_an_ollama_result_keeps_its_key_order(self) -> None:
        expected = ["Selected", "State", "Host", "Listening", "Executable", "Pid", "Message"]
        self.assertEqual(list(af.ollama_state({}, False)), expected)
        with mock.patch.object(af, "tcp_listening", return_value=False):
            self.assertEqual(list(af.ollama_state({}, True)), expected)
        self.assertEqual(list(af.start_ollama_server({"OllamaEnv": "bad"}, self.work / "state")), expected)

    def test_an_unspecified_address_is_never_probed(self) -> None:
        with socket.socket() as server:
            server.bind(("127.0.0.1", 0))
            server.listen(64)
            port = server.getsockname()[1]
            self.assertFalse(af.tcp_listening("0", port))
            self.assertNotEqual(af.ollama_state({"OllamaEnv": {"OLLAMA_HOST": f"0:{port}"}}, True)["State"], "already-running")
        # a resolver that returns only wildcard addresses must not make a connection to this machine
        infos = [
            (socket.AF_INET, socket.SOCK_STREAM, 6, "", ("0.0.0.0", 5)),
            (socket.AF_INET6, socket.SOCK_STREAM, 6, "", ("::", 5, 0, 0)),
        ]
        with mock.patch.object(af.socket, "getaddrinfo", return_value=infos), mock.patch.object(af.socket, "socket") as made:
            self.assertFalse(af.tcp_listening("wild", 5))
        made.assert_not_called()

    def test_a_name_of_separator_characters_is_a_valid_ollama_env_name(self) -> None:
        # Go and .NET keep U+001C to U+001F, which Python strip() removes
        self.assertEqual(af.parse_ollama_env({"OllamaEnv": {"\x1c": "x"}}), ({"\x1c": "x"}, ""))
        self.assertEqual(af.parse_ollama_env({"OllamaEnv": {"\u00a0": "x"}})[1], fleet_message("O12"))

    def test_the_selector_marks_ollama_unavailable_for_a_bad_ollama_env_only(self) -> None:
        manifest = self.manifest()
        manifest["Ollama"] = str(self.cli)
        manifest["OllamaEnv"] = {"A=B": "x"}
        seen: list = []
        af.run_launch_selection(manifest, self.install, interactive=True, selector=lambda model: seen.append(model) or None)
        self.assertEqual(seen[0]["Ollama"], {"Available": False, "Checked": False, "Note": fleet_message("O12")})
        # a port 0 address does not change availability
        manifest["OllamaEnv"] = {"OLLAMA_HOST": "127.0.0.1:0"}
        af.run_launch_selection(manifest, self.install, interactive=True, selector=lambda model: seen.append(model) or None)
        self.assertTrue(seen[1]["Ollama"]["Available"])

    def test_init_records_the_detected_ollama_path(self) -> None:
        fake = self.work / "ollama"
        fake.write_text("x\n", encoding="utf-8")
        fake.chmod(0o755)
        found = {"ollama": str(fake), "codex": str(self.cli)}
        with mock.patch.object(af.shutil, "which", side_effect=found.get):
            manifest = af.init_manifest(self.work / "one" / "manifest.json", [str(self.worktrees[0])])
        self.assertEqual(manifest["Ollama"], os.path.abspath(str(fake)))
        self.assertLess(list(manifest).index("Ollama"), list(manifest).index("Jobs"))
        self.assertEqual(json.loads((self.work / "one" / "manifest.json").read_text(encoding="utf-8")), manifest)
        del found["ollama"]
        with mock.patch.object(af.shutil, "which", side_effect=found.get):
            manifest = af.init_manifest(self.work / "two" / "manifest.json", [str(self.worktrees[0])])
        self.assertNotIn("Ollama", manifest)


if __name__ == "__main__":
    unittest.main()
