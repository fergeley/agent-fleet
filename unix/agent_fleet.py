#!/usr/bin/env python3
"""Cross-platform macOS and Linux (tmux) runtime for Agent Fleet 2.1.0."""

from __future__ import annotations

import argparse
import datetime
import hashlib
import ipaddress
import json
import os
import re
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
import uuid
from pathlib import Path
from typing import Any, Callable

SUPPORTED_CLIENTS = ("Codex", "Claude", "Antigravity", "OpenCode")
DEFAULT_CLIENT_ARGS = {
    "Codex": ["agents"],
    "Claude": ["agents"],
    "Antigravity": [],
    "OpenCode": [],
}
GIT_OVERRIDE_ENV = {
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_INDEX_FILE",
    "GIT_COMMON_DIR",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
}
# A name is compared with GIT_OVERRIDE_ENV by ASCII case only, as Windows does (OrdinalIgnoreCase, the case rule of its environment
# names), so it blocks GIT_dir on every platform, though Linux names are case sensitive. str.upper() would also map U+0131
# (dotless i) and U+017F (long s) to ASCII letters, and so would refuse a name that Windows accepts and that is not a Git variable.
ASCII_UPPER = {code: code - 32 for code in range(ord("a"), ord("z") + 1)}
JOB_ID_RE = re.compile(r"^[a-z][a-z0-9-]{0,31}\Z")  # \Z: $ would also accept an ID that ends with a newline
TAB_NAME_RE = re.compile(r"^[a-z0-9][a-z0-9 _-]{0,31}\Z")
HEX_COLOR_RE = re.compile(r"^#[0-9A-Fa-f]{6}\Z")
PROFILE_NAME_RE = re.compile(r"^[a-z][a-z0-9-]{0,31}\Z")
REPO_SLUG_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\Z")
VERSION_RE = re.compile(r"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\Z")  # [0-9]: \d also accepts digits of other scripts
COMMIT40_RE = re.compile(r"^[0-9a-f]{40}\Z")
UPDATE_PROTOCOLS = (2, 3)  # the release.json protocols that run_self_update accepts, the set of Get-FleetUpdateFiles
DEFAULT_UPDATE_REPO = "fergeley/agent-fleet"
MAX_COPY_FILE_BYTES = 10 * 1024 * 1024
MAX_COPY_FILES = 64
MAX_INCLUDE_BYTES = 64 * 1024


FLEET_JOBS_OPTION = "@agent_fleet_jobs"
NO_JOBS_RECORDED = "-"


def default_install_root() -> Path:
    xdg_data = os.environ.get("XDG_DATA_HOME", "").strip()
    base = Path(xdg_data) if xdg_data else Path.home() / ".local" / "share"
    return base / "agent-fleet"


def default_manifest_path() -> Path:
    xdg_cfg = os.environ.get("XDG_CONFIG_HOME", "").strip()
    base = Path(xdg_cfg) if xdg_cfg else Path.home() / ".config"
    return base / "agent-fleet" / "manifest.json"


def default_bin_dir() -> Path:
    return Path.home() / ".local" / "bin"


def validate_profile_name(profile: str) -> str:
    if not profile:
        return ""
    if not PROFILE_NAME_RE.match(profile):
        raise ValueError(f"Invalid profile name (use 1-32 lowercase letters, digits, or hyphens): {profile}")
    return profile


def resolve_manifest_path(explicit_manifest: str, install_root: Path, profile: str = "") -> Path:
    validate_profile_name(profile)
    if explicit_manifest:
        return Path(explicit_manifest)
    if profile:
        return install_root / "profiles" / profile / "manifest.json"
    return default_manifest_path()


def resolve_state_dir(install_root: Path, profile: str = "") -> Path:
    validate_profile_name(profile)
    if profile:
        return install_root / "profiles" / profile / "state"
    return install_root / "state"


def ensure_absolute_path(value: str, label: str = "Path") -> str:
    if not isinstance(value, str) or blank(value) or not os.path.isabs(value):
        raise ValueError(f"{label} must be an absolute path.")
    return os.path.normpath(value)


def resolve_final_dir(path: str | Path) -> str:
    return os.path.realpath(str(path))


def assert_no_git_overrides() -> None:
    for name in sorted(GIT_OVERRIDE_ENV):
        if name in os.environ:
            raise RuntimeError(f"Remove the inherited Git source override before launching: {name}")


def parse_job_args(job: dict[str, Any], job_id: str) -> list[str] | None:
    if "Args" not in job:
        return None
    raw = job["Args"]
    if not isinstance(raw, list) or any(not isinstance(item, str) for item in raw):
        raise ValueError(f"The Jobs Args field must be a string array for {job_id}.")
    # tmux reads an argument that ends with a semicolon as the end of its command, so the value would change or run another command.
    if any(item.endswith(";") for item in raw):
        raise ValueError(f"A Jobs Args entry for {job_id} cannot end with a semicolon, because tmux reads it as a command separator.")
    if any("\x00" in item for item in raw):  # an argument is a C string, so subprocess refuses NUL, but only when its step runs
        raise ValueError(f"A Jobs Args entry for {job_id} cannot contain a NUL character.")
    return list(raw)


def parse_job_env(job: dict[str, Any], job_id: str) -> dict[str, str] | None:
    if "Env" not in job:
        return None
    raw = job["Env"]
    if not isinstance(raw, dict):
        raise ValueError(f"The Jobs Env field must be an object for {job_id}.")
    parsed: dict[str, str] = {}
    for k, v in raw.items():
        # GO_SPACE is the white space of .NET Trim and IsNullOrWhiteSpace too: bare strip() also removes U+001C to U+001F.
        if not isinstance(k, str) or not k.strip(GO_SPACE) or not isinstance(v, str):
            raise ValueError(f"The Jobs Env entries must map non-empty keys to strings for {job_id}.")
        if "\x00" in k or "\x00" in v:
            raise ValueError(f"The Jobs Env for {job_id} cannot contain a NUL character in a key or value.")
        if "=" in k:  # env reads NAME=value at the first '=', and a name cannot hold one
            raise ValueError(f"The Jobs Env key {k} for {job_id} cannot contain '='.")
        if k.startswith("-"):  # env reads -NAME=value as an option, and uutils env reads the name after -u as one too
            raise ValueError(f"The Jobs Env key {k} for {job_id} cannot start with '-', because env would read it as an option.")
        if k.endswith(";"):  # the argument that reaches tmux is NAME=value, or the NAME after -u when the value is empty
            raise ValueError(f"The Jobs Env key {k} for {job_id} cannot end with a semicolon, because tmux reads it as a command separator.")
        if k.translate(ASCII_UPPER) in GIT_OVERRIDE_ENV:
            raise ValueError(f"The Jobs Env cannot override Git source variables: {k}")
        if v.endswith(";"):  # the argument that reaches tmux is NAME=value
            raise ValueError(f"The Jobs Env value of {k} for {job_id} cannot end with a semicolon, because tmux reads it as a command separator.")
        parsed[k] = v
    return parsed


def parse_job_tab(job: dict[str, Any], job_id: str) -> str:
    raw = job.get("Tab")
    if raw is None:
        return "fleet"
    if not isinstance(raw, str) or not raw.strip(GO_SPACE):
        raise ValueError(f"The Jobs Tab field must be a non-empty string for {job_id}.")
    tab = raw.strip(GO_SPACE)
    if not TAB_NAME_RE.match(tab):
        raise ValueError(f"The Jobs Tab name is invalid for {job_id}: {tab}")
    return tab


def validate_tab_colors(manifest: dict[str, Any]) -> dict[str, str]:
    raw = manifest.get("TabColors")
    if raw is None:
        return {}
    if not isinstance(raw, dict):
        raise ValueError("TabColors must be an object mapping tab names to #RRGGBB colors.")
    colors: dict[str, str] = {}
    for k, v in raw.items():
        if not isinstance(k, str) or not TAB_NAME_RE.match(k):
            raise ValueError(f"The TabColors tab name is invalid: {k}")
        if not isinstance(v, str) or not HEX_COLOR_RE.match(v):
            raise ValueError(f"TabColors value for {k} must be a #RRGGBB hex color.")
        colors[k] = v
    return colors


def client_arguments(client: str, custom_args: list[str] | None = None) -> list[str]:
    if custom_args is not None:
        return list(custom_args)
    if client not in DEFAULT_CLIENT_ARGS:
        raise ValueError(f"The Jobs client is unsupported: {client}")
    return list(DEFAULT_CLIENT_ARGS[client])


def assert_distinct_directories(raw_jobs: list[dict[str, Any]], job_ids: list[str]) -> None:
    """Refuse two jobs that share a directory when one of them is not selected, by text and with no file system access.

    Two selected jobs get the Git based check of validate_manifest. Limit: two spellings of one worktree
    (a symlink, a subfolder, or letters of another case on a volume that ignores case) are caught only when both
    jobs are selected.
    """
    for i, first in enumerate(raw_jobs):
        for second in raw_jobs[i + 1:]:
            if first["Id"] in job_ids and second["Id"] in job_ids:
                continue
            dirs = (first.get("Directory"), second.get("Directory"))
            # As on Windows, a directory that is missing, relative or holds a NUL is not compared, so it blocks nothing.
            if all(isinstance(d, str) and "\x00" not in d and os.path.isabs(d) for d in dirs) and os.path.normpath(dirs[0]) == os.path.normpath(dirs[1]):
                raise ValueError(f"Jobs {first['Id']} and {second['Id']} use the same worktree: {os.path.normpath(dirs[0])}")


def manifest_layout(manifest: dict[str, Any]) -> Any:
    """JobsLayout as Windows reads it: missing or null is SingleWindow. Any other value is returned as it is, for the caller to check."""
    layout = manifest.get("JobsLayout")
    return "SingleWindow" if layout is None else layout


def validate_manifest(manifest: dict[str, Any], job_id: str = "", job_ids: list[str] | None = None) -> tuple[str, list[dict[str, Any]]]:
    if job_ids is not None and not job_ids:
        # No job is selected. The launch starts and checks no job, and Windows reads no job of the plan either, so the plan checks
        # only what that launch reads: the job IDs, the layout and the tab colors. Two skipped jobs may share a directory.
        configured_jobs(manifest)
        layout = manifest_layout(manifest)
        if layout not in ("SingleWindow", "JobWindows"):
            raise ValueError("The Jobs layout is invalid.")
        validate_tab_colors(manifest)
        return layout, []
    assert_no_git_overrides()
    default_mode = manifest.get("DefaultMode", "Jobs")
    if default_mode != "Jobs":
        raise ValueError("Unix Agent Fleet supports DefaultMode 'Jobs' only.")
    layout = manifest_layout(manifest)
    if layout not in ("SingleWindow", "JobWindows"):
        raise ValueError("The Jobs layout is invalid.")
    validate_tab_colors(manifest)
    raw_jobs = configured_jobs(manifest)

    tab_counts: dict[str, int] = {}
    definitions: list[dict[str, Any]] = []
    for entry in raw_jobs:
        jid = entry["Id"]
        tab_name = parse_job_tab(entry, jid)
        tab_counts[tab_name] = tab_counts.get(tab_name, 0) + 1
        if tab_counts[tab_name] > 4:
            raise ValueError(f"Tab '{tab_name}' exceeds the limit of 4 panes per tab.")
        if len(tab_counts) > 4:
            raise ValueError("Configure at most 4 distinct tabs in SingleWindow.")
        if job_id and jid != job_id:
            continue
        if job_ids is not None and jid not in job_ids:
            continue
        client = entry.get("Client")
        if client not in SUPPORTED_CLIENTS:
            raise ValueError(f"The Jobs client is unsupported: {'' if client is None else client}")
        raw_directory = str(entry.get("Directory", ""))
        # The NUL check comes first, so that its one line is the answer whatever else is wrong with the directory.
        if "\x00" in raw_directory:
            raise ValueError(f"The Jobs directory for {jid} cannot contain a NUL character.")
        directory = ensure_absolute_path(raw_directory, "Job Directory")
        # As on Windows, where Windows Terminal reads a semicolon in the directory as a command separator.
        if ";" in directory:
            raise ValueError(f"The Jobs directory for {jid} cannot contain a semicolon: {directory}")
        if not os.path.isdir(directory):
            raise ValueError(f"The configured directory is unavailable: {directory}")
        exe = ensure_absolute_path(str(manifest.get(client, "")), client)
        if exe.endswith(";"):
            raise ValueError(f"The {client} path cannot end with a semicolon, because tmux reads it as a command separator: {exe}")
        if not (os.path.isfile(exe) and os.access(exe, os.X_OK)):
            raise ValueError(f"The configured executable is unavailable: {client}")
        custom_args = parse_job_args(entry, jid)
        custom_env = parse_job_env(entry, jid)
        definitions.append(
            {
                "Id": jid,
                "Client": client,
                "Tab": tab_name,
                "Directory": directory,
                "Executable": exe,
                "NativeArguments": client_arguments(client, custom_args),
                "NativeEnv": custom_env,
            }
        )

    if job_id and len(definitions) != 1:
        raise ValueError(f"The Jobs ID is not configured: {job_id}")

    # A job that a launch adds to a running session must not share a directory with a job that the session holds, and the record
    # of the session lists IDs only. So every pair of jobs in the manifest is checked, except two jobs that the launch selects,
    # which get the Git based check below. The check compares the directories that the manifest names now, as text, with the
    # limit of assert_distinct_directories. Limit: it cannot see an edit of the manifest while jobs run. A renamed job, or a
    # job that moved while another job now names its old directory, can put two agents into one worktree, as the README says.
    # launch_tmux refuses to add a job to a SingleWindow session that holds a job that the manifest no longer lists. Unlike
    # Windows, which focuses an open job for -Job, Unix opens nothing for a job that the session already holds.
    if job_id:
        assert_distinct_directories(raw_jobs, [job_id])
    if job_ids is not None:
        assert_distinct_directories(raw_jobs, job_ids)
    seen_git_dirs: set[str] = set()
    for job in definitions:
        git_proc = subprocess.run(
            ["git", "-C", job["Directory"], "rev-parse", "--absolute-git-dir"],
            capture_output=True,
            text=True,
        )
        if git_proc.returncode != 0 or not git_proc.stdout.strip(GO_SPACE):
            raise ValueError(f"The configured worker is not a Git worktree: {job['Directory']}")
        canonical_git = resolve_final_dir(git_proc.stdout.strip(GO_SPACE))
        if canonical_git in seen_git_dirs:
            raise ValueError("Jobs must identify distinct Git worktrees.")
        seen_git_dirs.add(canonical_git)
        head_proc = subprocess.run(
            ["git", "-C", job["Directory"], "rev-parse", "HEAD"],
            capture_output=True,
            text=True,
        )
        if head_proc.returncode != 0 or not head_proc.stdout.strip(GO_SPACE):
            raise ValueError(f"The Jobs Git HEAD is unavailable: {job['Directory']}")
        job["GitDirectory"] = canonical_git
        job["ObservedHead"] = head_proc.stdout.strip(GO_SPACE)

    return layout, definitions


def tmux_literal(text: str) -> str:
    """The text as a tmux argument that tmux expands as a format, so that # reads as itself.

    tmux expands formats in the -c start directory and the -n window name. A folder such as C#Projects would start the
    client in another folder, and #(command) would run the command.
    """
    return text.replace("#", "##")


def pane_command(exe: str, args: list[str], env: dict[str, str] | None = None) -> list[str]:
    """The command of a tmux pane as separate arguments.

    tmux reads a command of one argument as a shell command (default-shell -c), so a space or shell character in the
    client path would reach the shell. env gives a second argument, and runs the client by its path.
    An empty value removes the variable (env -u, which GNU and BSD env both read), as on Windows. env reads -u only before NAME=value.
    parse_job_env refuses a name that starts with - or ends with ;, so that no NAME or NAME=value is read as an option or ends the command.
    """
    cmd = [exe, *args]
    unsets = [arg for k, v in (env or {}).items() if v == "" for arg in ("-u", k)]
    pairs = unsets + [f"{k}={v}" for k, v in (env or {}).items() if v != ""]
    if not pairs and len(cmd) > 1:
        return cmd
    if "=" in exe:  # env would read the path as a variable assignment
        raise ValueError(f"The client path cannot contain '=', because env would read it as a variable: {exe}")
    return ["env", *pairs, *cmd]


def build_pane_command(job: dict[str, Any]) -> list[str]:
    return pane_command(job["Executable"], job["NativeArguments"], job.get("NativeEnv"))


def tmux_session_name(install_root: Path, suffix: str, profile: str = "") -> str:
    validate_profile_name(profile)
    raw = str(install_root) if not profile else f"{install_root}|{profile}"
    tag = hashlib.sha256(raw.encode("utf-8")).hexdigest()[:8]
    return f"agent-fleet-{tag}-{suffix}"


# new-session, new-window and split-window print the IDs of what they create. A later step names its target by
# these IDs: a position (window 0, pane 0) depends on base-index and pane-base-index, and a window that ended shifts it.
PANE_IDS_FORMAT = "#{window_id} #{pane_id}"
PLACEHOLDER_RE = re.compile(r"^\{(pane|window):([a-z][a-z0-9-]{0,31})\}\Z")


def pane_placeholder(job_id: str) -> str:
    """The target of the pane that the step of this job creates. run_session_plan fills in its ID."""
    return "{pane:" + job_id + "}"


def window_placeholder(job_id: str) -> str:
    """The target of the window that holds the pane that the step of this job creates."""
    return "{window:" + job_id + "}"


def _build_tab_split_commands(session: str, tab_name: str, jobs: list[dict[str, Any]], create_session: bool) -> list[tuple[list[str], str | None]]:
    """The tmux steps of one tab, each with the ID of the job whose pane it opens (None for select-layout)."""
    steps: list[tuple[list[str], str | None]] = []
    first = jobs[0]
    ids = ["-P", "-F", PANE_IDS_FORMAT]
    # Every target names the exact session: new-window by =NAME:, and a later step by =NAME:@WINDOW.%PANE (a pane) or
    # =NAME:@WINDOW (a window) once run_session_plan fills in the IDs. A bare name is a prefix, and a bare %ID could
    # reach another tmux server's pane when the session is gone, so tmux must find the ID in this session or refuse.
    if create_session:
        steps.append((["new-session", "-d", *ids, "-s", session, "-n", tab_name, "-c", tmux_literal(first["Directory"]), *build_pane_command(first)], first["Id"]))
    else:
        steps.append((["new-window", *ids, "-t", tmux_window_target(session), "-n", tab_name, "-c", tmux_literal(first["Directory"]), *build_pane_command(first)], first["Id"]))

    def split(direction: str, source: dict[str, Any], job: dict[str, Any]) -> tuple[list[str], str | None]:
        return (["split-window", *ids, direction, "-t", pane_placeholder(source["Id"]), "-c", tmux_literal(job["Directory"]), *build_pane_command(job)], job["Id"])

    layout_step = (["select-layout", "-t", window_placeholder(first["Id"]), "even-horizontal" if len(jobs) == 2 else "tiled"], None)
    if len(jobs) == 2:
        steps.append(split("-h", jobs[0], jobs[1]))
        steps.append(layout_step)
    elif len(jobs) == 3:
        steps.append(split("-h", jobs[0], jobs[1]))
        steps.append(split("-v", jobs[0], jobs[2]))
        steps.append(layout_step)
    elif len(jobs) == 4:
        steps.append(split("-h", jobs[0], jobs[1]))
        steps.append(split("-v", jobs[1], jobs[3]))
        steps.append(split("-v", jobs[0], jobs[2]))
        steps.append(layout_step)
    return steps


def build_launch_plan(
    manifest: dict[str, Any],
    install_root: Path,
    job_id: str = "",
    profile: str = "",
    job_ids: list[str] | None = None,
) -> dict[str, Any]:
    layout, jobs = validate_manifest(manifest, job_id=job_id, job_ids=job_ids)
    if not jobs:
        empty: dict[str, Any] = {"Mode": "Jobs", "Layout": layout, "Profile": profile or None}
        if layout == "SingleWindow":
            empty["Tabs"] = []
        empty["Sessions"] = []
        return empty
    if layout == "SingleWindow":
        session = tmux_session_name(install_root, "single", profile=profile)
        tab_groups: dict[str, list[dict[str, Any]]] = {}
        for job in jobs:
            tab_groups.setdefault(job["Tab"], []).append(job)
        steps: list[tuple[list[str], str | None]] = []
        tabs_meta = []
        for idx, (tab_name, tab_jobs) in enumerate(tab_groups.items()):
            steps.extend(_build_tab_split_commands(session, tab_name, tab_jobs, create_session=(idx == 0)))
            tabs_meta.append({"Tab": tab_name, "JobIds": [j["Id"] for j in tab_jobs]})
        return {
            "Mode": "Jobs",
            "Layout": "SingleWindow",
            "Profile": profile or None,
            "Tabs": tabs_meta,
            "Sessions": [{"SessionName": session, "TmuxCommands": [c for c, _ in steps], "StepJobs": [j for _, j in steps], "Jobs": jobs}],
        }

    sessions = []
    for job in jobs:
        session = tmux_session_name(install_root, job["Id"], profile=profile)
        sessions.append(
            {
                "SessionName": session,
                "TmuxCommands": [
                    ["new-session", "-d", "-P", "-F", PANE_IDS_FORMAT, "-s", session, "-n", job["Id"], "-c", tmux_literal(job["Directory"]), *build_pane_command(job)]
                ],
                "StepJobs": [job["Id"]],
                "Jobs": [job],
            }
        )
    return {"Mode": "Jobs", "Layout": "JobWindows", "Profile": profile or None, "Sessions": sessions}


LAUNCH_PREFS_SCHEMA_VERSION = 1
DEFAULT_OLLAMA_HOST = "127.0.0.1"
DEFAULT_OLLAMA_PORT = "11434"


def utc_now_text() -> str:
    """The current UTC time in the .NET round-trip form: 7 fractional digits."""
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f") + "0Z"


def launch_preferences_path(install_root: Path, profile: str = "") -> Path:
    validate_profile_name(profile)
    if profile:
        return install_root / "profiles" / profile / "launch-preferences.json"
    return install_root / "launch-preferences.json"


def _reject_json_constant(name: str) -> Any:
    raise ValueError(f"Not strict JSON: {name}")


# A launch-preferences.json that nests deeper than this is not valid JSON, as on Windows, where JsonDocumentOptions.MaxDepth is
# the same number. The outer object counts as 1. Python alone would read about 1000 levels, and the count at which it stops
# depends on the interpreter, so the limit is stated here.
LAUNCH_PREFS_MAX_DEPTH = 64


def json_depth(value: Any) -> int:
    """How deep the objects and arrays of a parsed JSON value nest: 0 for a scalar, 1 for a container that holds none."""
    depth = 0
    level = [value] if isinstance(value, (dict, list)) else []
    while level:
        depth += 1
        level = [child for item in level for child in (item.values() if isinstance(item, dict) else item) if isinstance(child, (dict, list))]
    return depth


def read_launch_preferences(path: Path) -> dict[str, Any] | None:
    """Return the saved launch preferences, None when nothing exists at path, ValueError when the file is invalid.

    Each message is "{reason}: {path}", the same text as on Windows (tests/fleet-messages.json), with no parser or OS detail.
    """

    def invalid(reason: str) -> ValueError:
        return ValueError(f"{reason}: {path}")

    try:
        # O_NONBLOCK, so that a named pipe with no writer opens at once and is refused below instead of blocking the read
        fd = os.open(path, os.O_RDONLY | getattr(os, "O_NONBLOCK", 0))
    except FileNotFoundError:
        return None
    except (OSError, ValueError):
        raise invalid("The launch preferences file cannot be read")
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):  # a pipe or a device could block or never end
            raise invalid("The launch preferences file cannot be read")
        with os.fdopen(fd, "rb") as handle:
            fd = -1  # the handle owns the descriptor now
            raw_text = handle.read().decode("utf-8-sig")  # a byte order mark is ignored
    except (OSError, UnicodeDecodeError):
        raise invalid("The launch preferences file cannot be read")
    finally:
        if fd >= 0:
            os.close(fd)
    try:
        # json.loads accepts NaN and Infinity by default, which RFC 8259 does not
        raw = json.loads(raw_text, parse_constant=_reject_json_constant)
    except (ValueError, RecursionError):
        raise invalid("The launch preferences file is not valid JSON")
    if json_depth(raw) > LAUNCH_PREFS_MAX_DEPTH:
        raise invalid("The launch preferences file is not valid JSON")
    if not isinstance(raw, dict):
        raise invalid("The launch preferences file must hold a JSON object")
    version = raw.get("SchemaVersion")
    if type(version) is not int or version != LAUNCH_PREFS_SCHEMA_VERSION:  # 1.0 and true are not the integer 1
        raise invalid("The launch preferences SchemaVersion must be 1")
    dont_ask = raw.get("DontAskAgain", False)
    if not isinstance(dont_ask, bool):
        raise invalid("The launch preferences DontAskAgain value must be true or false")
    jobs = raw.get("Jobs", {})
    if not isinstance(jobs, dict):
        raise invalid("The launch preferences Jobs value must be an object")
    for key, value in jobs.items():
        if not isinstance(key, str) or not JOB_ID_RE.match(key) or not isinstance(value, bool):
            raise invalid("The launch preferences Jobs value must map job IDs to true or false")
    services = raw.get("Services", {})
    if not isinstance(services, dict):
        raise invalid("The launch preferences Services value must be an object")
    ollama = services.get("Ollama", False)
    if not isinstance(ollama, bool):
        raise invalid("The launch preferences Services.Ollama value must be true or false")
    return {
        "SchemaVersion": LAUNCH_PREFS_SCHEMA_VERSION,
        "DontAskAgain": dont_ask,
        "Jobs": dict(jobs),
        "Services": {"Ollama": ollama},
    }


def read_launch_preferences_or_none(path: Path) -> dict[str, Any] | None:
    try:
        return read_launch_preferences(path)
    except ValueError:
        return None


def write_launch_preferences(path: Path, selection: dict[str, Any]) -> None:
    """Atomically save a selection of the form {"Jobs": {id: bool}, "Ollama": bool, "DontAskAgain": bool}."""
    payload = {
        "SchemaVersion": LAUNCH_PREFS_SCHEMA_VERSION,
        "DontAskAgain": bool(selection.get("DontAskAgain", False)),
        "Jobs": {k: bool(v) for k, v in selection.get("Jobs", {}).items()},
        "Services": {"Ollama": bool(selection.get("Ollama", False))},
        "SavedAtUtc": utc_now_text(),
    }
    target = Path(path)
    target.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(dir=str(target.parent), prefix=".launch-preferences.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(json.dumps(payload, indent=2) + "\n")
        os.replace(tmp_name, target)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def configured_jobs(manifest: dict[str, Any]) -> list[dict[str, Any]]:
    """Return the Jobs list after the checks that decide whether a launch can start at all, with the manifest's messages."""
    raw = manifest.get("Jobs")
    if not isinstance(raw, list) or not (1 <= len(raw) <= 16):
        raise ValueError("Configure 1 to 16 Jobs entries.")
    seen: set[str] = set()
    for entry in raw:
        if not isinstance(entry, dict):
            raise ValueError("Each Jobs entry must be an object.")
        job_id = entry.get("Id")
        if not isinstance(job_id, str) or not JOB_ID_RE.match(job_id):
            raise ValueError("Every Jobs entry needs an explicit lowercase ASCII ID of 1 to 32 filename-safe characters.")
        if job_id in seen:
            raise ValueError(f"The Jobs ID is duplicated: {job_id}")
        seen.add(job_id)
    return raw


def manifest_job_ids(manifest: dict[str, Any]) -> list[str]:
    return [entry["Id"] for entry in configured_jobs(manifest)]


def launch_selection(manifest: dict[str, Any], prefs: dict[str, Any] | None) -> dict[str, Any]:
    saved_jobs = prefs["Jobs"] if prefs else {}
    selected: list[str] = []
    skipped: list[str] = []
    for jid in manifest_job_ids(manifest):
        (skipped if saved_jobs.get(jid) is False else selected).append(jid)
    return {
        "Source": "saved" if prefs else "default",
        "DontAskAgain": bool(prefs and prefs.get("DontAskAgain")),
        "SelectedJobs": selected,
        "SkippedJobs": skipped,
        "Ollama": bool(prefs and prefs.get("Services", {}).get("Ollama")),
    }


def has_terminal() -> bool:
    """True when input and output are both terminals. A stream is None when its file descriptor is closed."""
    try:
        return bool(sys.stdin and sys.stdin.isatty() and sys.stdout and sys.stdout.isatty())
    except (AttributeError, ValueError):
        return False


def is_interactive_session() -> bool:
    # Trimmed as Windows trims it: bare strip() also removes U+001C to U+001F, which .NET Trim keeps.
    return has_terminal() and os.environ.get("CI", "").strip(GO_SPACE).lower() in ("", "0", "false")


def prompt_launch_selection(model: dict[str, Any], read_line: Any = input, write: Any = print) -> dict[str, Any] | None:
    """Text checklist for a terminal. Returns the choices, or None when the user cancels."""
    jobs = [dict(j) for j in model["Jobs"]]
    ollama = dict(model["Ollama"])
    ollama_available = bool(ollama.get("Available"))
    # A saved choice to start ollama shows as checked while ollama cannot be found. The person can turn it off, but not on.
    ollama_checked = bool(ollama.get("Checked"))
    dont_ask = bool(model.get("DontAskAgain"))
    job_checked = {j["Id"]: bool(j.get("Checked")) for j in jobs}
    ollama_number = len(jobs) + 1
    dont_ask_number = len(jobs) + 2
    drawn = False

    def mark(on: bool) -> str:
        return "[x]" if on else "[ ]"

    def draw() -> None:
        nonlocal drawn
        if drawn:
            write("")
        drawn = True
        write(str(model.get("Title") or "Agent Fleet"))
        write("Choose what Agent Fleet starts.")
        for idx, job in enumerate(jobs, start=1):
            tab = str(job.get("Tab") or "fleet").strip(GO_SPACE)
            suffix = "" if tab == "fleet" else f", tab {tab}"
            write(f"  {idx}. {mark(job_checked[job['Id']])} {job['Id']} ({job['Client']}){suffix}")
        note = ollama.get("Note") or "not found"
        if ollama_available:
            write(f"  {ollama_number}. {mark(ollama_checked)} Start headless ollama serve")
        elif ollama_checked:
            write(f"  {ollama_number}. [x] Start headless ollama serve (unavailable: {note} It stays saved as on until you turn it off.)")
        else:
            write(f"  {ollama_number}. [-] Start headless ollama serve (unavailable: {note})")
        write(f"  {dont_ask_number}. {mark(dont_ask)} Do not ask again (remember my choices)")
        write("     Run agent-fleet --select to show this prompt again.")
        write("Type numbers to toggle (space or comma separated), Enter to launch, q to cancel.")

    draw()
    while True:
        try:
            line = read_line("> ")
        except (EOFError, KeyboardInterrupt):
            return None
        text = str(line).strip().lower()
        if text in ("q", "quit"):
            return None
        if text == "":
            if any(job_checked.values()) or (ollama_checked and ollama_available):  # ollama that cannot start is not something to launch
                return {"Jobs": dict(job_checked), "Ollama": ollama_checked, "DontAskAgain": dont_ask}
            write("Nothing is selected. Toggle at least one entry, or type q to cancel.")
            continue
        for typed in re.split(r"[\s,]+", text):
            if not typed:
                continue
            # "05" is entry 5, as "01" is entry 1; a message repeats what the person typed.
            token = str(int(typed)) if re.fullmatch(r"[0-9]{1,4}", typed) else typed
            if token == "d" or token == str(dont_ask_number):
                dont_ask = not dont_ask
            elif token == str(ollama_number):
                if ollama_available:
                    ollama_checked = not ollama_checked
                elif ollama_checked:
                    ollama_checked = False  # unavailable: the saved "on" can be turned off, and nothing turns it on
                else:
                    write(f"Ollama cannot be started: {ollama.get('Note') or 'not found'}")
            elif re.fullmatch(r"[0-9]{1,4}", token) and 1 <= int(token) <= len(jobs):  # ASCII only: isdigit accepts U+00B2, int() does not
                jid = jobs[int(token) - 1]["Id"]
                job_checked[jid] = not job_checked[jid]
            else:
                write(f"Unknown entry '{typed}'. Use numbers 1 to {dont_ask_number}, d, Enter or q.")
        draw()


def run_launch_selection(
    manifest: dict[str, Any],
    install_root: Path,
    profile: str = "",
    force_select: bool = False,
    interactive: bool | None = None,
    selector: Any = None,
) -> dict[str, Any]:
    configured_jobs(manifest)  # before the preferences are read or anything is asked
    path = launch_preferences_path(install_root, profile)
    prefs = read_launch_preferences_or_none(path)
    current = launch_selection(manifest, prefs)
    # A remembered choice that now selects nothing (its jobs left the manifest) is not a choice to keep,
    # and the selector then opens with "Do not ask again" unchecked, also under --select.
    saved_dont_ask = bool(prefs and prefs.get("DontAskAgain"))
    stale = saved_dont_ask and not (current["SelectedJobs"] or current["Ollama"])
    if saved_dont_ask and not force_select and not stale:
        return {"Result": "launch", "Prompted": False, "Reason": "remembered"}
    if interactive is None:
        interactive = is_interactive_session()
    if not interactive:
        if force_select:
            raise RuntimeError("--select needs an interactive terminal.")
        return {"Result": "launch", "Prompted": False, "Reason": "non-interactive"}
    ollama = find_ollama(manifest)
    available = ollama["Path"] is not None
    model = {
        "Title": f"Agent Fleet ({profile})" if profile else "Agent Fleet",
        "Jobs": [
            {
                "Id": entry["Id"],
                "Client": entry.get("Client", ""),
                "Tab": entry["Tab"].strip(GO_SPACE) if isinstance(entry.get("Tab"), str) and entry["Tab"].strip(GO_SPACE) else "fleet",
                "Checked": entry["Id"] in current["SelectedJobs"],
            }
            for entry in configured_jobs(manifest)
        ],
        # A saved "on" shows as checked while ollama cannot be found: the person can turn it off, but cannot turn it on.
        "Ollama": {"Available": available, "Checked": current["Ollama"], "Note": ollama["Note"]},
        "DontAskAgain": current["DontAskAgain"] and not stale,
    }
    choice = (selector or prompt_launch_selection)(model)
    if choice is None:
        return {"Result": "cancel", "Prompted": True, "Reason": "cancelled"}
    selection = {
        "Jobs": {jid: bool(choice.get("Jobs", {}).get(jid, False)) for jid in manifest_job_ids(manifest)},
        # While ollama cannot be found, the box can only turn a saved "on" off: the saved value and the choice must both be on.
        "Ollama": bool(choice.get("Ollama")) if available else bool(choice.get("Ollama")) and current["Ollama"],
        "DontAskAgain": bool(choice.get("DontAskAgain")),
    }
    try:
        write_launch_preferences(path, selection)
    except OSError as exc:
        return {"Result": "error", "Prompted": True, "Reason": "not-saved", "Message": f"Agent Fleet could not save your launch choice, so it started nothing: {exc}"}
    # The launch applies this choice, not the file: another Fleet command could write the file after this save.
    return {"Result": "launch", "Prompted": True, "Reason": "selected", "Selection": selection}


def parse_ollama_env(manifest: dict[str, Any]) -> tuple[dict[str, str], str]:
    """Return the OllamaEnv overrides and an error note (empty when valid). The notes are O11, O12 and O18 of tests/fleet-messages.json."""
    raw = manifest.get("OllamaEnv")
    if raw is None:
        return {}, ""
    if not isinstance(raw, dict):
        return {}, "The OllamaEnv manifest field must be an object that maps names to strings."
    parsed: dict[str, str] = {}
    for key, value in raw.items():
        # Blank means Unicode white space as Go and .NET see it, not what Python str.strip() removes.
        if not isinstance(key, str) or not key.strip(GO_SPACE) or "=" in key or not isinstance(value, str):
            return {}, "The OllamaEnv manifest field must map non-empty names without '=' to strings."
        if "\x00" in key or "\x00" in value:  # Windows would cut the value there, and Python refuses to start the server
            return {}, "The OllamaEnv manifest field cannot contain a NUL character."
        parsed[key] = value
    return parsed, ""


def _ollama_path_follows_the_rule(path: Any) -> bool:
    """The rule for a path that Fleet puts in a command: absolute, printable ASCII, no double quote or percent sign."""
    return (
        isinstance(path, str)
        and not blank(path)
        and os.path.isabs(path)
        and not any(ord(ch) < 0x20 or ord(ch) > 0x7E for ch in path)
        and '"' not in path
        and "%" not in path
    )


def find_ollama(manifest: dict[str, Any]) -> dict[str, Any]:
    """Find the ollama program. Path is None when there is none, and Note then says why (O13 to O16 and the OllamaEnv notes)."""
    _, env_note = parse_ollama_env(manifest)
    if env_note:
        return {"Path": None, "Source": None, "Note": env_note}
    configured = manifest.get("Ollama")
    if configured is not None:
        if not _ollama_path_follows_the_rule(configured):
            return {
                "Path": None,
                "Source": "manifest",
                "Note": "The Ollama manifest field must be an absolute path to ollama with printable ASCII characters only and no double quote or percent sign.",
            }
        path = os.path.normpath(configured)
        if os.path.isfile(path) and os.access(path, os.X_OK):
            return {"Path": path, "Source": "manifest", "Note": ""}
        return {"Path": None, "Source": "manifest", "Note": f"The configured ollama was not found or is not a program: {path}"}
    found = shutil.which("ollama")  # Windows also looks in a standard install folder, macOS and Linux do not
    if found:
        detected = os.path.abspath(found)  # a relative PATH entry gives a relative path
        if _ollama_path_follows_the_rule(detected):
            return {"Path": detected, "Source": "detected", "Note": ""}
        return {
            "Path": None,
            "Source": None,
            "Note": f"ollama is at {detected}, but Fleet accepts only a path with printable ASCII characters and no quote or percent sign. "
            "Install Ollama in such a folder and set Ollama in manifest.json.",
        }
    return {"Path": None, "Source": None, "Note": "ollama was not found. Install Ollama, or set Ollama in manifest.json."}


def _split_host_port(hostport: str) -> tuple[str, str]:
    """Split HOST:PORT like Go net.SplitHostPort. Raises ValueError when there is no port or the form is bad."""
    i = hostport.rfind(":")
    if i < 0:
        raise ValueError("missing port")
    if hostport.startswith("["):
        end = hostport.find("]")
        if end < 0 or end + 1 == len(hostport) or end + 1 != i:
            raise ValueError("bad bracketed address")
        host, start_host, start_port = hostport[1:end], 1, end + 1
    else:
        host, start_host, start_port = hostport[:i], 0, 0
        if ":" in host:
            raise ValueError("too many colons")
    if "[" in hostport[start_host:] or "]" in hostport[start_port:]:
        raise ValueError("unexpected bracket")
    return host, hostport[i + 1:]


def _parse_ip(text: str) -> str | None:
    """Return the Go style text of an IP address, or None when text is not one."""
    if "%" in text:
        return None
    try:
        ip = ipaddress.ip_address(text)
    except ValueError:
        return None
    if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped is not None:
        return str(ip.ipv4_mapped)
    return str(ip)


# Go unicode.IsSpace, which is also the white space of .NET Trim, TrimStart and IsNullOrWhiteSpace. Python str.strip() also
# removes U+001C..U+001F, which they keep, so every text that Windows trims is stripped with this set: the manifest, the
# command line, git and client output. Limit: the XDG paths, the output of tmux and who, and the typed answers of the prompt are
# Unix only, and keep a bare strip().
GO_SPACE = "\t\n\v\f\r \u0085\u00a0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200a\u2028\u2029\u202f\u205f\u3000"


def powershell_text(value: Any) -> str:
    """[string]$value in PowerShell for a JSON value: null is empty, a boolean is True or False, a number or text is its text."""
    if value is None:
        return ""
    if isinstance(value, bool):
        return "True" if value else "False"
    return str(value)


def fold_ordinal_ignore_case(text: str) -> str:
    """A key that is equal for two texts exactly when .NET OrdinalIgnoreCase finds them equal (checked for every character of the
    Basic Multilingual Plane): the simple uppercase of each character. str.upper() differs in two ways, which this undoes: it
    maps U+0131 and U+017F to I and S, where .NET keeps them, and it gives two or more characters for a few such as U+1F80, where
    .NET maps by the one character of the titlecase."""
    folded = []
    for char in text:
        upper = char.upper()
        if char in "\u0131\u017f":
            upper = char
        elif len(upper) != 1:
            title = char.title()
            upper = title if len(title) == 1 else char
        folded.append(upper)
    return "".join(folded)


def blank(text: str) -> bool:
    """.NET IsNullOrWhiteSpace: empty, or only the white space of GO_SPACE."""
    return not text.strip(GO_SPACE)



def _go_port(port: str, default: int) -> int:
    """Go strconv.ParseInt(port, 10, 32) and Ollama's 0..65535 check, else the default. Never converts a long string."""
    match = re.fullmatch(r"([+-]?)([0-9]+)", port)
    if match is None:
        return default
    digits = match.group(2).lstrip("0")
    if len(digits) > 10:  # beyond int32 whatever the value, and int() has a limit on digits
        return default
    number = int(digits or "0")
    if (match.group(1) == "-" and number > 0) or number > 65535:
        return default
    return number


def ollama_endpoint(host_value: str | None) -> dict[str, Any]:
    """Parse OLLAMA_HOST like Ollama envconfig.Var and Host, then map a wildcard host to loopback for probing.

    tests/ollama-host-cases.json holds the rules and the cases. The port can be 0, which Ollama turns into
    a random port. Fleet cannot probe that, so the caller must handle it.
    """
    text = (host_value or "").strip(GO_SPACE).strip("\"'").strip(GO_SPACE)
    default_port = int(DEFAULT_OLLAMA_PORT)
    if "://" in text:
        scheme, hostport = text.split("://", 1)
        if scheme == "http":
            default_port = 80
        elif scheme == "https":
            default_port = 443
    elif text == "ollama.com":
        hostport = "ollama.com:443"
    else:
        hostport = text
    hostport = hostport.split("/", 1)[0]
    try:
        host, port = _split_host_port(hostport)
    except ValueError:
        host, port = DEFAULT_OLLAMA_HOST, str(default_port)
        ip = _parse_ip(hostport.strip("[]"))
        if ip is not None:
            host = ip
        elif hostport:
            host = hostport
    number = _go_port(port, default_port)
    # A zone is not part of the address for the wildcard test: [::%1] listens on every interface. Only an IPv6
    # literal has a zone, so zoned IPv4 text such as 0.0.0.0%1 stays as written, and so does 0.0.0.0%a:b, whose colons are
    # in the zone: the part before the % must hold one.
    before_zone = host.split("%", 1)[0]
    base = before_zone if ":" in before_zone else host
    if host == "" or _parse_ip(base) in ("0.0.0.0", "::"):
        host = DEFAULT_OLLAMA_HOST
    else:
        host = _parse_ip(host) or host
    display = f"[{host}]:{number}" if ":" in host else f"{host}:{number}"
    return {"Host": host, "Port": number, "Display": display, "Raw": host_value or ""}


def _resolve(host: str, port: int, timeout: float) -> list[Any]:
    """getaddrinfo has no timeout, so it runs in a daemon thread that is left behind when it is too slow."""
    found: list[Any] = []

    def lookup() -> None:
        try:
            found.extend(socket.getaddrinfo(host, port, type=socket.SOCK_STREAM))
        except (OSError, UnicodeError, OverflowError):
            pass

    worker = threading.Thread(target=lookup, daemon=True)
    worker.start()
    worker.join(timeout)
    return [] if worker.is_alive() else list(found)


def _is_unspecified(address: str) -> bool:
    try:
        return ipaddress.ip_address(address.split("%", 1)[0]).is_unspecified
    except ValueError:
        return False


def tcp_listening(host: str, port: int, timeout: float = 0.5) -> bool:
    """Try every address of host, IPv4 first, so that the order of name resolution cannot hide a server."""
    infos = _resolve(host, port, timeout)
    # An unspecified address (0.0.0.0, ::) is never a place that a server answers: on Linux and macOS a connect to it
    # reaches this machine, so a name such as "0" would find any server on the port.
    addresses = [info for info in infos if info[0] in (socket.AF_INET, socket.AF_INET6) and not _is_unspecified(info[4][0])]
    addresses.sort(key=lambda info: info[0] != socket.AF_INET)
    for family, kind, proto, _, address in addresses:
        try:
            with socket.socket(family, kind, proto) as probe:
                probe.settimeout(timeout)
                probe.connect(address)
                return True
        except OSError:
            continue
    return False


def _ollama_endpoint_for(manifest: dict[str, Any]) -> tuple[dict[str, Any] | None, dict[str, str], str]:
    """Return the endpoint, the OllamaEnv overrides and the OllamaEnv problem. A problem leaves no endpoint."""
    env, note = parse_ollama_env(manifest)
    if note:
        return None, env, note
    host_value = env["OLLAMA_HOST"] if "OLLAMA_HOST" in env else os.environ.get("OLLAMA_HOST", "")
    return ollama_endpoint(host_value), env, ""


def _ollama_result(
    state: str,
    host: str | None,
    executable: str | None,
    message: str,
    selected: bool = True,
    pid: int | None = None,
    listening: bool | None = None,
) -> dict[str, Any]:
    return {"Selected": selected, "State": state, "Host": host, "Listening": listening, "Executable": executable, "Pid": pid, "Message": message}


def _searched_ollama(manifest: dict[str, Any], env_note: str) -> dict[str, Any]:
    """Search for the program. A broken OllamaEnv is left out, so that the search still says where the program is."""
    return find_ollama({key: value for key, value in manifest.items() if key != "OllamaEnv"} if env_note else manifest)


def _port_zero_result(endpoint: dict[str, Any], executable: str | None) -> dict[str, Any]:
    message = f"OLLAMA_HOST asks for port 0, a random port. Fleet cannot check a server there, so it does not start one: {endpoint['Raw']}"
    return _ollama_result("unavailable", endpoint["Display"], executable, message)


def ollama_state(manifest: dict[str, Any], selected: bool, probe: bool = True) -> dict[str, Any]:
    """Describe the ollama service for plan and status output. Never starts anything.

    The order is: not selected, a broken OllamaEnv (no address, so nothing is probed and the shell's OLLAMA_HOST is
    not used instead), port 0, then the probe. A service that is not selected, or not probed yet (probe=False),
    has Listening None, which means not checked.
    """
    endpoint, _, env_note = _ollama_endpoint_for(manifest)
    found = _searched_ollama(manifest, env_note)
    host = endpoint["Display"] if endpoint is not None else None
    listening: bool | None = None
    if not selected:
        result = _ollama_result("disabled", host, found["Path"], "ollama serve is not selected.", selected=False)
    elif endpoint is None:
        result = _ollama_result("unavailable", None, found["Path"], env_note)
    elif endpoint["Port"] == 0:
        result = _port_zero_result(endpoint, found["Path"])
    elif not probe:
        result = _ollama_result("not-checked", host, found["Path"], f"ollama serve is checked on {host} after the sessions start.")
    else:
        listening = tcp_listening(endpoint["Host"], endpoint["Port"])
        if listening:
            result = _ollama_result("already-running", host, found["Path"], f"A server listens on {host}.")
        elif found["Path"] is None:
            result = _ollama_result("unavailable", host, None, found["Note"])
        else:
            result = _ollama_result("not-running", host, found["Path"], f"Nothing listens on {host}. A launch starts ollama serve.")
    result["Listening"] = listening
    return result


def start_ollama_server(
    manifest: dict[str, Any],
    state_dir: Path,
    ready_timeout: float = 5.0,
    popen: Any = subprocess.Popen,
    settle: float = 1.0,
) -> dict[str, Any]:
    """Start a detached `ollama serve` unless the endpoint already answers. Never raises, never stops it.

    The message texts are O4 to O10 and O17 of tests/fleet-messages.json. Executable is what the search found in every state.
    After the first successful probe, settle seconds decide whether the server that answers is Fleet's: when Fleet's own
    process exits in that time (the address was in use), a second probe decides. If another server still listens, the state
    is already-running. Otherwise the answer was Fleet's own server, which stopped, so the state is unavailable.
    """
    endpoint, env_overrides, env_note = _ollama_endpoint_for(manifest)
    if endpoint is None:
        return _ollama_result("unavailable", None, _searched_ollama(manifest, env_note)["Path"], env_note)
    host = endpoint["Display"]
    found = None
    try:
        found = find_ollama(manifest)
        exe = found["Path"]
        if endpoint["Port"] == 0:
            return _port_zero_result(endpoint, exe)
        if tcp_listening(endpoint["Host"], endpoint["Port"]):
            message = f"A server already listens on {host}. Fleet did not start another."
            return _ollama_result("already-running", host, exe, message, listening=True)
        if exe is None:
            return _ollama_result("unavailable", host, None, found["Note"], listening=False)
        env = dict(os.environ)
        for name, value in env_overrides.items():
            # An empty value removes the variable, as FleetJobs.ps1 does on Windows.
            if value:
                env[name] = value
            else:
                env.pop(name, None)
        spawn_args: dict[str, Any] = {"stdin": subprocess.DEVNULL, "stderr": subprocess.STDOUT, "env": env, "cwd": os.path.dirname(exe)}
        if os.name == "nt":
            spawn_args["creationflags"] = getattr(subprocess, "DETACHED_PROCESS", 0x00000008) | getattr(subprocess, "CREATE_NEW_PROCESS_GROUP", 0x00000200)
        else:
            spawn_args["start_new_session"] = True
        state_dir = Path(state_dir)
        state_dir.mkdir(parents=True, exist_ok=True)
        log_path = state_dir / "ollama-serve.log"
        # Each start replaces the log of the one before. O_APPEND keeps a server from an earlier
        # start, which may still write to this file, writing at the end instead of past a hole.
        fd = os.open(log_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_APPEND | getattr(os, "O_BINARY", 0), 0o644)
        with os.fdopen(fd, "wb") as log_handle:
            proc = popen([exe, "serve"], stdout=log_handle, **spawn_args)
        deadline = time.monotonic() + ready_timeout
        while True:
            if tcp_listening(endpoint["Host"], endpoint["Port"]):
                try:
                    code = proc.wait(timeout=settle)
                except subprocess.TimeoutExpired:
                    return _ollama_result("started", host, exe, f"Started ollama serve on {host}.", pid=proc.pid, listening=True)
                # Fleet's process stopped, so the answer that it gave may have been its own. Another server still listens
                # only if the probe finds one now.
                if tcp_listening(endpoint["Host"], endpoint["Port"]):
                    message = f"A server already listens on {host}. The ollama serve that Fleet started stopped."
                    return _ollama_result("already-running", host, exe, message, listening=True)
                message = f"ollama serve exited with code {code}, and nothing listens on {host}. See {log_path}."
                return _ollama_result("unavailable", host, exe, message, pid=proc.pid, listening=False)
            code = proc.poll()
            if code is not None:
                message = f"ollama serve exited with code {code} before it listened on {host}. See {log_path}."
                return _ollama_result("unavailable", host, exe, message, pid=proc.pid, listening=False)
            if time.monotonic() >= deadline:
                message = f"Started ollama serve, but it did not listen on {host} within {int(ready_timeout)} seconds. See {log_path}."
                return _ollama_result("started", host, exe, message, pid=proc.pid, listening=False)
            time.sleep(0.1)
    except Exception as exc:  # the launch must continue without ollama
        return _ollama_result("unavailable", host, found["Path"] if found else None, f"ollama serve could not start: {exc}")


def launch_summary(
    manifest: dict[str, Any],
    install_root: Path,
    profile: str = "",
    probe: bool = True,
    chosen: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """probe=False leaves the ollama endpoint unchecked, for a launch that starts it after the sessions.

    chosen is the selection that the selector returned. It is used as it is, and the saved file is not read.
    """
    problem = ""
    if chosen is not None:
        prefs: dict[str, Any] | None = {"DontAskAgain": chosen["DontAskAgain"], "Jobs": chosen["Jobs"], "Services": {"Ollama": chosen["Ollama"]}}
    else:
        try:
            prefs = read_launch_preferences(launch_preferences_path(install_root, profile))
        except ValueError as exc:
            prefs, problem = None, str(exc)  # an invalid file launches every job
    selection = launch_selection(manifest, prefs)
    return {
        "Selection": selection["Source"],
        "DontAskAgain": selection["DontAskAgain"],
        "SelectedJobs": selection["SelectedJobs"],
        "SkippedJobs": selection["SkippedJobs"],
        "Problem": problem,
        "Services": {"Ollama": ollama_state(manifest, selection["Ollama"], probe=probe)},
    }


def git_status(directory: str) -> dict[str, Any]:
    empty = {"State": "unavailable", "Branch": None, "Head": None, "DirtyCount": None, "Ahead": None, "Behind": None}
    if not directory or not os.path.isdir(directory):
        return empty
    try:
        proc = subprocess.run(
            ["git", "-C", directory, "status", "--porcelain=v2", "--branch"],
            capture_output=True,
            # A branch or path name that is not UTF-8 is shown with replacement characters, not raised out of -Status.
            encoding="utf-8",
            errors="replace",
            timeout=3,
        )
    except (OSError, subprocess.SubprocessError):  # as on Windows, a Git that is missing or too slow leaves the Git state unavailable
        return empty
    if proc.returncode != 0:
        return empty
    branch = None
    head = None
    ahead = None
    behind = None
    dirty = 0
    for line in proc.stdout.split(chr(10)):  # not splitlines(): PowerShell splits at line breaks only
        if line.startswith("# branch.oid "):
            oid = line[13:].strip(GO_SPACE)
            if oid and oid != "(initial)":
                head = oid
        elif line.startswith("# branch.head "):
            branch = line[14:].strip(GO_SPACE)
        elif line.startswith("# branch.ab "):
            m = re.match(r"^# branch\.ab \+([0-9]+) -([0-9]+)\Z", line)
            if m:
                ahead = int(m.group(1))
                behind = int(m.group(2))
        elif line and not line.startswith("#"):
            dirty += 1
    return {"State": "observed", "Branch": branch, "Head": head, "DirtyCount": dirty, "Ahead": ahead, "Behind": behind}


def claude_sessions(claude_exe: str) -> dict[str, Any]:
    empty = {"State": "unavailable", "Sessions": []}
    if not claude_exe or not os.path.isfile(claude_exe):
        return empty
    try:
        if os.path.getsize(claude_exe) == 0:
            return empty
        # Output that is not UTF-8 is read with replacement characters, as git's is, so it cannot stop the whole status.
        proc = subprocess.run([claude_exe, "agents", "--json", "--all"], capture_output=True, encoding="utf-8", errors="replace", timeout=5)
        if proc.returncode != 0 or not proc.stdout.strip(GO_SPACE):
            return empty
        parsed = json.loads(proc.stdout)
        return {"State": "observed", "Sessions": parsed if isinstance(parsed, list) else [parsed]}
    except (OSError, subprocess.SubprocessError, json.JSONDecodeError, RecursionError):
        return empty


def tmux_session_target(session: str) -> str:
    """The -t of a command that takes a session: has-session, attach-session, switch-client and kill-session.

    tmux -t takes a name prefix, so agent-fleet-x-api would match a session agent-fleet-x-api2. = asks for the exact name.
    """
    return "=" + session


def tmux_window_target(session: str) -> str:
    """The -t of a command that takes a window or a pane: new-window, set-option and show-options.

    '=NAME' alone is no target for them (set-option says "no such session"). '=NAME:' is the exact session, and a window
    of another session with a similar name is not read as it. A pane that Fleet opened is named by its IDs instead, as
    '=NAME:@WINDOW.%PANE' ({pane:JOB}), and its window as '=NAME:@WINDOW' ({window:JOB}).
    """
    return f"={session}:"


def tmux_has_session(session: str) -> bool:
    proc = subprocess.run(["tmux", "has-session", "-t", tmux_session_target(session)], capture_output=True, text=True)
    return proc.returncode == 0


def status_snapshot(manifest: dict[str, Any], install_root: Path, job_id: str = "", profile: str = "") -> dict[str, Any]:
    layout = manifest_layout(manifest)
    has_tmux = bool(shutil.which("tmux"))
    held_by_session: dict[str, list[str] | None] = {}
    rows = []
    for entry in configured_jobs(manifest):
        jid = entry.get("Id", "")
        if job_id and jid != job_id:
            continue
        session = tmux_session_name(install_root, "single" if layout == "SingleWindow" else jid, profile=profile)
        tmux_state = "absent"
        if has_tmux and tmux_has_session(session):
            tmux_state = "observed"
            if layout == "SingleWindow":
                # The shared session holds the jobs that Fleet opened in it: those selected when it started, and those that a later launch added.
                if session not in held_by_session:
                    held_by_session[session] = tmux_session_jobs(session)
                held = held_by_session[session]
                if held is not None and jid not in held:
                    tmux_state = "absent"
        # As the Windows status: a text tab trimmed, "fleet" when it is missing or blank, and any other value as it is
        # (0 and false included). A launch refuses a tab that is not a non-empty string.
        tab = entry.get("Tab")
        if isinstance(tab, str):
            tab = tab.strip(GO_SPACE)
        rows.append(
            {
                "Id": jid,
                "Configured": {
                    "Client": entry.get("Client"),
                    "Tab": "fleet" if tab is None or tab == "" else tab,
                    "Directory": entry.get("Directory"),
                },
                "Session": {"Name": session, "State": tmux_state},
                "Git": git_status(str(entry.get("Directory", ""))),
            }
        )
    return {
        "SchemaVersion": 2,
        "Result": "observed",
        "Profile": profile or None,
        "Jobs": rows,
        "ProviderSessions": {"Claude": claude_sessions(str(manifest.get("Claude", "")))},
        "Launch": launch_summary(manifest, install_root, profile=profile),
    }


def _assert_safe_rel_copy_path(raw: str) -> str:
    if not isinstance(raw, str) or blank(raw):
        raise ValueError("Worktree copy path cannot be empty.")
    cleaned = raw.strip(GO_SPACE)
    if os.path.isabs(cleaned) or cleaned.startswith(("/", "\\")) or ":" in cleaned:
        raise ValueError(f"Worktree copy path must be relative: {cleaned}")
    if "*" in cleaned or "?" in cleaned:
        raise ValueError(f"Worktree copy path cannot contain wildcards: {cleaned}")
    parts = [p for p in re.split(r"[/\\]", cleaned) if True]
    for seg in parts:
        if not seg or seg in (".", "..") or seg.lower() == ".git":
            raise ValueError(f"Worktree copy path contains a blocked segment: {cleaned}")
    return os.path.join(*parts)


def get_relative_copy_paths(repo_root: Path, manifest: dict[str, Any] | None = None, allow_include: bool = False) -> list[str]:
    raw_entries: list[str] = []
    if manifest and manifest.get("WorktreeCopyFiles") is not None:
        wcf = manifest["WorktreeCopyFiles"]
        if not isinstance(wcf, list) or any(not isinstance(x, str) for x in wcf):
            raise ValueError("WorktreeCopyFiles must be an array of relative file paths.")
        raw_entries.extend(wcf)
    if allow_include:
        inc_path = repo_root / ".worktreeinclude"
        if inc_path.exists() or inc_path.is_symlink():
            if inc_path.is_symlink():
                raise ValueError(".worktreeinclude cannot be a symlink.")
            if not inc_path.is_file() or inc_path.stat().st_size > MAX_INCLUDE_BYTES:
                raise ValueError(".worktreeinclude is invalid or exceeds 64 KiB.")
            for line in inc_path.read_text(encoding="utf-8-sig").split(chr(10)):  # not splitlines(): it also breaks at U+001C, U+0085, U+2028
                trimmed = line.strip(GO_SPACE)
                if not trimmed or trimmed.startswith("#"):
                    continue
                raw_entries.append(trimmed)
    seen: set[str] = set()
    result: list[str] = []
    for entry in raw_entries:
        rel = _assert_safe_rel_copy_path(entry)
        key = fold_ordinal_ignore_case(rel)
        if key not in seen:
            seen.add(key)
            result.append(rel)
    if len(result) > MAX_COPY_FILES:
        raise ValueError(f"Worktree copy list exceeds {MAX_COPY_FILES} files.")
    return result


def _assert_no_symlink_between(path: Path, root: Path) -> None:
    cur = path
    root_real = os.path.realpath(str(root))
    while True:
        if cur.is_symlink():
            raise ValueError(f"Path contains a symlink: {cur}")
        if os.path.realpath(str(cur)) == root_real or cur == cur.parent:
            break
        cur = cur.parent


def copy_worktree_files(repo_root: Path, target_worktree: Path, rel_paths: list[str]) -> tuple[list[str], list[dict[str, str]]]:
    copied: list[str] = []
    skipped: list[dict[str, str]] = []
    if not rel_paths:
        return copied, skipped
    canon_repo = Path(resolve_final_dir(repo_root))
    canon_target = Path(resolve_final_dir(target_worktree))
    for rel in rel_paths:
        src = canon_repo / rel
        if not src.exists() and not src.is_symlink():
            skipped.append({"Path": rel, "Reason": "missing"})
            continue
        if src.is_symlink():
            raise ValueError(f"Worktree copy source cannot be a symlink: {rel}")
        _assert_no_symlink_between(src, canon_repo)
        if src.is_dir():
            raise ValueError(f"Worktree copy entry must be a regular file: {rel}")
        if src.stat().st_size > MAX_COPY_FILE_BYTES:
            raise ValueError(f"Worktree copy file exceeds 10 MiB limit: {rel}")
        src_parent_real = resolve_final_dir(src.parent)
        canon_repo_str = str(canon_repo)
        if not (src_parent_real == canon_repo_str or src_parent_real.startswith(canon_repo_str + os.sep)):
            raise ValueError(f"Worktree copy source escapes repository root: {rel}")
        dst = canon_target / rel
        dst_parent = dst.parent
        # Ensure existing destination ancestors contain no symlinks
        probe = dst
        while True:
            if probe.exists() or probe.is_symlink():
                _assert_no_symlink_between(probe, canon_target)
                break
            if probe == canon_target or probe == probe.parent:
                break
            probe = probe.parent
        if dst.exists() or dst.is_symlink():
            skipped.append({"Path": rel, "Reason": "exists"})
            continue
        dst_parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(src, dst, follow_symlinks=False)
        copied.append(rel)
    return copied, skipped


def known_worktrees(install_root: Path, default_manifest: Path | None = None) -> tuple[set[str], set[str]]:
    dirs: set[str] = set()
    git_dirs: set[str] = set()
    manifest_files: list[Path] = []
    root_manifest = default_manifest if default_manifest is not None else default_manifest_path()
    if root_manifest.is_file():
        manifest_files.append(root_manifest)
    profiles_dir = install_root / "profiles"
    if profiles_dir.is_dir():
        for p in profiles_dir.iterdir():
            pm = p / "manifest.json"
            if pm.is_file():
                manifest_files.append(pm)
    for mp in manifest_files:
        # As on Windows, a manifest of a profile that cannot be read protects no worktree. The manifest that a command
        # was given is read first by main, which refuses a broken one, so that its protection is never dropped silently.
        try:
            data = json.loads(mp.read_text(encoding="utf-8"))
            jobs = data.get("Jobs") if isinstance(data, dict) else None
            for job in jobs if isinstance(jobs, list) else []:
                d = str(job.get("Directory", "")) if isinstance(job, dict) else ""
                if d and os.path.isdir(d):
                    dirs.add(resolve_final_dir(d))
                    gd = subprocess.run(["git", "-C", d, "rev-parse", "--absolute-git-dir"], capture_output=True, text=True)
                    if gd.returncode == 0 and gd.stdout.strip(GO_SPACE):
                        git_dirs.add(resolve_final_dir(gd.stdout.strip(GO_SPACE)))
        except (OSError, ValueError, RecursionError):
            pass
    return dirs, git_dirs


def new_worktree(
    repo: str,
    path: str,
    base_ref: str = "main",
    branch: str = "",
    lock: bool = False,
    manifest: dict[str, Any] | None = None,
    allow_worktree_include: bool = False,
) -> dict[str, Any]:
    repo_abs = ensure_absolute_path(repo, "Repository")
    target_abs = ensure_absolute_path(path, "Worktree path")
    if blank(base_ref) or base_ref.strip(GO_SPACE).startswith("-"):
        raise ValueError(f"Invalid base ref: {base_ref}")
    if not blank(branch) and branch.strip(GO_SPACE).startswith("-"):
        raise ValueError(f"Invalid branch name: {branch}")
    if os.path.exists(target_abs):
        raise ValueError(f"The target worktree path already exists: {target_abs}")
    top_proc = subprocess.run(["git", "-C", repo_abs, "rev-parse", "--show-toplevel"], capture_output=True, text=True)
    if top_proc.returncode != 0 or not top_proc.stdout.strip(GO_SPACE):
        raise ValueError(f"The path is not a Git repository: {repo_abs}")
    top_real = resolve_final_dir(top_proc.stdout.strip(GO_SPACE))
    target_real = resolve_final_dir(target_abs)
    if target_real == top_real or target_real.startswith(top_real + os.sep):
        raise ValueError(f"Worktree path must be outside the repository: {target_abs}")

    copy_root = Path(top_real)
    common_proc = subprocess.run(["git", "-C", repo_abs, "rev-parse", "--git-common-dir"], capture_output=True, text=True)
    if common_proc.returncode == 0 and common_proc.stdout.strip(GO_SPACE):
        cdir = common_proc.stdout.strip(GO_SPACE)
        if not os.path.isabs(cdir):
            cdir = os.path.abspath(os.path.join(repo_abs, cdir))
        cparent = os.path.dirname(os.path.normpath(cdir))
        if os.path.isdir(cparent):
            copy_root = Path(resolve_final_dir(cparent))

    use_include = bool(allow_worktree_include or (manifest and manifest.get("AllowWorktreeInclude")))
    rel_copy_paths = get_relative_copy_paths(copy_root, manifest=manifest, allow_include=use_include)

    os.makedirs(os.path.dirname(target_abs), exist_ok=True)
    cmd = ["git", "-C", repo_abs, "worktree", "add"]
    if lock:
        cmd.append("--lock")
    cmd.extend(["-b", branch, target_abs, base_ref] if not blank(branch) else ["--detach", target_abs, base_ref])
    add_proc = subprocess.run(cmd, capture_output=True, text=True)
    if add_proc.returncode != 0:
        raise RuntimeError(f"git worktree add failed: {add_proc.stderr.strip(GO_SPACE)}")
    copied, skipped = copy_worktree_files(copy_root, Path(target_abs), rel_copy_paths)
    return {
        "Result": "created",
        "Path": target_abs,
        "Branch": "(detached)" if blank(branch) else branch,
        "BaseRef": base_ref,
        "Locked": lock,
        "CopiedFiles": copied,
        "SkippedFiles": skipped,
    }


def clean_worktree(
    path: str,
    install_root: Path,
    base_ref: str = "",
    dry_run: bool = False,
    force: bool = False,
    manifest_path: Path | None = None,
) -> dict[str, Any]:
    abs_path = ensure_absolute_path(path, "Worktree path")
    p = Path(abs_path)
    if p.is_symlink():
        raise ValueError(f"Refusing to remove symlinked worktree path: {abs_path}")
    if not p.is_dir():
        raise ValueError(f"The worktree directory does not exist: {abs_path}")
    canon_target = resolve_final_dir(abs_path)

    gd_proc = subprocess.run(["git", "-C", canon_target, "rev-parse", "--absolute-git-dir"], capture_output=True, text=True)
    cd_proc = subprocess.run(["git", "-C", canon_target, "rev-parse", "--git-common-dir"], capture_output=True, text=True)
    if gd_proc.returncode != 0 or cd_proc.returncode != 0 or not gd_proc.stdout.strip(GO_SPACE):
        raise ValueError(f"The path is not a Git worktree: {canon_target}")
    canon_git = resolve_final_dir(gd_proc.stdout.strip(GO_SPACE))
    raw_common = cd_proc.stdout.strip(GO_SPACE)
    if not os.path.isabs(raw_common):
        raw_common = os.path.join(canon_target, raw_common)
    canon_common = resolve_final_dir(raw_common)
    if canon_git == canon_common:
        raise ValueError(f"Refusing to remove the main Git repository checkout: {canon_target}")

    common_parent = os.path.dirname(canon_common)
    wt_list_proc = subprocess.run(["git", "-C", common_parent, "worktree", "list", "--porcelain"], capture_output=True, text=True)
    if wt_list_proc.returncode != 0:
        raise RuntimeError("Could not inspect repository worktree list.")
    found = False
    is_locked = False
    matched = False
    for line in wt_list_proc.stdout.split(chr(10)):  # not splitlines(): PowerShell splits at line breaks only
        if line.startswith("worktree "):
            wt_real = resolve_final_dir(line[9:].strip(GO_SPACE))
            matched = wt_real == canon_target
            if matched:
                found = True
        elif matched and (line == "locked" or line.startswith("locked ")):
            is_locked = True
    if not found:
        raise ValueError(f"Directory is not a registered linked worktree: {canon_target}")

    dirs, git_dirs = known_worktrees(install_root, manifest_path)
    if canon_git in git_dirs or canon_target in dirs:
        raise ValueError(f"Refusing to remove a worktree configured in Agent Fleet: {canon_target}")

    cwd_real = resolve_final_dir(os.getcwd())
    if cwd_real == canon_target or cwd_real.startswith(canon_target + os.sep):
        raise ValueError(f"Refusing to remove the current working directory or its ancestor: {canon_target}")

    porcelain = subprocess.run(["git", "-C", canon_target, "status", "--porcelain"], capture_output=True, text=True)
    if porcelain.returncode != 0:
        raise RuntimeError(f"Could not inspect Git status for {canon_target}")
    dirty = bool(porcelain.stdout.strip(GO_SPACE))
    if dirty and not force:
        raise ValueError("Worktree has uncommitted changes. Commit/discard or pass --force.")

    head_proc = subprocess.run(["git", "-C", canon_target, "rev-parse", "HEAD"], capture_output=True, text=True)
    wt_head = head_proc.stdout.strip(GO_SPACE)
    up_proc = subprocess.run(["git", "-C", canon_target, "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"], capture_output=True, text=True)
    unpushed = 0
    if up_proc.returncode == 0 and up_proc.stdout.strip(GO_SPACE):
        cnt_proc = subprocess.run(["git", "-C", canon_target, "rev-list", "--count", "@{u}..HEAD"], capture_output=True, text=True)
        if cnt_proc.returncode == 0 and cnt_proc.stdout.strip(GO_SPACE).isdigit():
            unpushed = int(cnt_proc.stdout.strip(GO_SPACE))
        if unpushed > 0 and not force:
            raise ValueError(f"Worktree has {unpushed} unpushed commit(s) ahead of {up_proc.stdout.strip(GO_SPACE)}.")

    merge_target = ""
    if not blank(base_ref):
        if base_ref.strip(GO_SPACE).startswith("-"):
            raise ValueError(f"Invalid base_ref: {base_ref}")
        chk = subprocess.run(["git", "-C", common_parent, "rev-parse", "--verify", f"{base_ref.strip(GO_SPACE)}^{{commit}}"], capture_output=True, text=True)
        if chk.returncode != 0:
            raise ValueError(f"Base ref not found: {base_ref}")
        merge_target = base_ref.strip(GO_SPACE)
    else:
        for cand in ("origin/HEAD", "refs/heads/main", "refs/heads/master", "refs/heads/develop", "HEAD"):
            chk = subprocess.run(["git", "-C", common_parent, "rev-parse", "--verify", f"{cand}^{{commit}}"], capture_output=True, text=True)
            if chk.returncode == 0:
                merge_target = cand
                break
    merged = False
    if merge_target:
        anc = subprocess.run(["git", "-C", common_parent, "merge-base", "--is-ancestor", wt_head, merge_target], capture_output=True, text=True)
        merged = anc.returncode == 0
    if not merged and not force:
        raise ValueError(f"Worktree HEAD ({wt_head[:8]}) is not merged into {merge_target}. Pass --force to override.")

    commands = []
    if is_locked:
        commands.append(["git", "-C", common_parent, "worktree", "unlock", canon_target])
    rm_cmd = ["git", "-C", common_parent, "worktree", "remove", *(["--force"] if force else []), canon_target]
    commands.append(rm_cmd)

    if dry_run:
        return {
            "Result": "dry-run",
            "Path": canon_target,
            "Locked": is_locked,
            "Dirty": dirty,
            "UnpushedCommits": unpushed,
            "MergedInto": merge_target if merged else None,
            "Commands": commands,
        }

    for cmd in commands:
        res = subprocess.run(cmd, capture_output=True, text=True)
        if res.returncode != 0:
            raise RuntimeError(f"Worktree cleanup failed: {res.stderr.strip(GO_SPACE)}")
    return {"Result": "removed", "Path": canon_target, "WasLocked": is_locked, "Forced": force, "MergedInto": merge_target if merged else None}


def open_tab(
    manifest: dict[str, Any],
    install_root: Path,
    client: str,
    directory: str = "",
    repository: str = "",
    branch: str = "",
    base_ref: str = "main",
    tab_title: str = "",
    client_args: list[str] | None = None,
    lock: bool = False,
    allow_worktree_include: bool = False,
    profile: str = "",
    manifest_path: Path | None = None,
    plan_only: bool = False,
) -> dict[str, Any]:
    if client not in SUPPORTED_CLIENTS:
        raise ValueError(f"OpenTab client is unsupported: {client}")
    exe = ensure_absolute_path(str(manifest.get(client, "")), client)
    if not (os.path.isfile(exe) and os.access(exe, os.X_OK)):
        raise ValueError(f"The configured executable is unavailable: {client}")
    if not blank(branch) and branch.strip(GO_SPACE).startswith("-"):
        raise ValueError(f"Invalid branch name: {branch}")
    if blank(base_ref) or base_ref.strip(GO_SPACE).startswith("-"):
        raise ValueError(f"Invalid base ref: {base_ref}")
    # As on Windows, where Windows Terminal reads a semicolon in these as a command separator. tmux does the same.
    if ";" in exe:
        raise ValueError(f"Client executable path cannot contain a semicolon: {exe}")
    if ";" in tab_title:
        raise ValueError("The --tab-title cannot contain a semicolon.")
    resolved_args = client_arguments(client, client_args)
    if any(";" in arg for arg in resolved_args):
        raise ValueError("Client arguments passed to --open-tab cannot contain a semicolon.")
    created_wt = None
    new_candidate: tuple[str, str] | None = None
    target_dir = directory
    if blank(target_dir):
        if blank(branch) or blank(repository):
            raise ValueError("--open-tab requires either --directory or both --repository and --branch.")
        repo_abs = ensure_absolute_path(repository, "Repository")
        top_proc = subprocess.run(["git", "-C", repo_abs, "rev-parse", "--show-toplevel"], capture_output=True, text=True)
        if top_proc.returncode != 0 or not top_proc.stdout.strip(GO_SPACE):
            raise ValueError(f"The path is not a Git repository: {repo_abs}")
        repo_top = top_proc.stdout.strip(GO_SPACE)
        # The PowerShell -replace ignores case, which puts U+212A (Kelvin sign, equal to k) in the class of letters and keeps it.
        slug = re.sub("[^A-Za-z0-9._\u212a-]+", "-", branch).strip("-")
        if not slug:
            raise ValueError(f"Could not derive folder name from branch: {branch}")
        target_dir = os.path.join(os.path.dirname(repo_top), f"{os.path.basename(repo_top)}-{slug}")
        new_candidate = (repo_top, target_dir)
    else:
        target_dir = ensure_absolute_path(target_dir, "Directory")
        if not os.path.isdir(target_dir):
            raise ValueError(f"The directory is unavailable: {target_dir}")

    if ";" in target_dir:
        raise ValueError(f"The --open-tab directory cannot contain a semicolon: {target_dir}")
    win_name = tab_title.strip(GO_SPACE) if not blank(tab_title) else (f"{client}:{branch}" if not blank(branch) else f"{client}:{os.path.basename(target_dir)}")
    if ";" in win_name:  # a branch name can hold one
        raise ValueError("A tmux argument cannot contain a semicolon, because tmux reads it as a command separator.")
    pane = pane_command(exe, resolved_args)  # refused here too, before the worktree exists
    # Refused before the worktree exists, so that a refused tab leaves no worktree or branch behind.
    if new_candidate and not plan_only:
        created_wt = new_worktree(new_candidate[0], new_candidate[1], base_ref=base_ref, branch=branch, lock=lock, manifest=manifest, allow_worktree_include=allow_worktree_include)
        target_dir = created_wt["Path"]

    if os.path.isdir(target_dir):
        gd = subprocess.run(["git", "-C", target_dir, "rev-parse", "--absolute-git-dir"], capture_output=True, text=True)
        if gd.returncode != 0 or not gd.stdout.strip(GO_SPACE):
            raise ValueError(f"Directory is not a Git worktree: {target_dir}")
        _, known_gits = known_worktrees(install_root, manifest_path)
        if resolve_final_dir(gd.stdout.strip(GO_SPACE)) in known_gits:
            raise ValueError(f"The worktree is already owned by a configured Agent Fleet job: {target_dir}")

    session = tmux_session_name(install_root, "single", profile=profile)
    if shutil.which("tmux") and tmux_has_session(session):
        tmux_cmd = ["new-window", "-t", tmux_window_target(session), "-n", tmux_literal(win_name), "-c", tmux_literal(target_dir), *pane]
        target = "existing"
    else:
        tmux_cmd = ["new-session", "-d", "-s", session, "-n", tmux_literal(win_name), "-c", tmux_literal(target_dir), *pane]
        target = "new"
    if not plan_only:
        if not shutil.which("tmux"):
            raise RuntimeError("Agent Fleet on macOS/Linux requires tmux on PATH.")
        subprocess.run(["tmux", *tmux_cmd], check=True)
        if target == "new":
            # A session that only a tab opened holds no job, so a later full launch opens every selected job in it.
            # A client that exits at once ends the session, and then there is nothing to record.
            tmux_record_jobs(session, NO_JOBS_RECORDED)
    return {
        "Result": "planned" if plan_only else "opened",
        "WindowTarget": target,
        "SessionName": session,
        "TmuxCommand": tmux_cmd,
        "Client": client,
        "Directory": target_dir,
        "Worktree": created_wt,
    }


def dispatch_task(manifest: dict[str, Any], install_root: Path, client: str, directory: str, prompt: str, model: str = "", name: str = "", profile: str = "") -> dict[str, Any]:
    if client not in ("Claude", "Codex"):
        raise ValueError(f"Dispatch supports Claude or Codex only: {client}")
    if blank(prompt):
        raise ValueError("Dispatch requires a non-empty --prompt.")
    dir_abs = ensure_absolute_path(directory, "Directory")
    if not os.path.isdir(dir_abs):
        raise ValueError(f"The dispatch directory is unavailable: {dir_abs}")
    exe = ensure_absolute_path(str(manifest.get(client, "")), client)
    if client == "Claude":
        # The prompt is the last argument, so Claude would read a leading - as an option. Windows refuses it the same way, after the same trim.
        if prompt.lstrip(GO_SPACE).startswith("-"):
            raise ValueError("A Claude dispatch prompt cannot start with -. Start it with a word.")
        cmd = [exe, "--bg"]
        if not blank(model):
            cmd.extend(["--model", model])
        if not blank(name):
            cmd.extend(["--name", name])
        cmd.append(prompt)
        proc = subprocess.run(cmd, cwd=dir_abs, capture_output=True, text=True)
        if proc.returncode != 0:
            raise RuntimeError(f"Claude background dispatch failed: {proc.stderr.strip(GO_SPACE)} {proc.stdout.strip(GO_SPACE)}".strip(GO_SPACE))
        return {"Result": "dispatched", "Client": "Claude", "Directory": dir_abs, "Output": proc.stdout.strip(GO_SPACE)}

    state_dir = resolve_state_dir(install_root, profile)
    state_dir.mkdir(parents=True, exist_ok=True)
    # A random name, as on Windows: two dispatches in the same millisecond must not share a log or a prompt file.
    log_path = state_dir / f"dispatch-codex-{uuid.uuid4().hex}.jsonl"
    cmd = [exe, "exec", "-C", dir_abs, "--json"]
    if not blank(model):
        cmd.extend(["-m", model])
    # codex exec reads its prompt from standard input when the prompt argument is -, as on Windows. A prompt in the
    # arguments would be read as an option or as a subcommand such as review. surrogateescape gives back the bytes of an
    # argument that is not valid UTF-8.
    cmd.append("-")
    prompt_path = Path(f"{log_path}.prompt.txt")
    prompt_path.write_bytes(prompt.encode("utf-8", "surrogateescape"))
    with log_path.open("w", encoding="utf-8") as log_handle, prompt_path.open("rb") as prompt_handle:
        proc = subprocess.Popen(cmd, cwd=dir_abs, stdin=prompt_handle, stdout=log_handle, stderr=subprocess.STDOUT, start_new_session=True)
    return {"Result": "dispatched", "Client": "Codex", "Directory": dir_abs, "Pid": proc.pid, "LogPath": str(log_path)}


def queue_message(manifest: dict[str, Any], thread: str, message: str, resume: bool = False) -> dict[str, Any]:
    if blank(thread) or blank(message):
        raise ValueError("Queue requires --thread and --message.")
    exe = ensure_absolute_path(str(manifest.get("Codex", "")), "Codex")
    cmd = [exe, "queue", "--thread", thread, "--message", message]
    if resume:
        cmd.append("--resume")
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        raise RuntimeError(f"Codex queue failed: {proc.stderr.strip(GO_SPACE)} {proc.stdout.strip(GO_SPACE)}".strip(GO_SPACE))
    return {"Result": "queued", "Client": "Codex", "Thread": thread, "Output": proc.stdout.strip(GO_SPACE)}


def discover_clients() -> dict[str, str]:
    bins = {"Codex": "codex", "Claude": "claude", "Antigravity": "agy", "OpenCode": "opencode"}
    found: dict[str, str] = {}
    for client, binary in bins.items():
        resolved = shutil.which(binary)
        if resolved:
            found[client] = resolve_final_dir(resolved)
    return found


def init_manifest(manifest_path: Path, worktrees: list[str], layout: str = "SingleWindow", update_repo: str = "") -> dict[str, Any]:
    if manifest_path.exists():
        raise FileExistsError(f"The manifest already exists: {manifest_path}")
    clients = discover_clients()
    if not clients:
        raise RuntimeError("No supported agent CLI (codex, claude, agy, opencode) was found on PATH.")
    if not (1 <= len(worktrees) <= 16):
        raise ValueError("Pass 1 to 16 distinct Git worktrees via --worktree.")
    client_names = list(clients.keys())
    jobs = [
        {
            "Id": f"job-{i + 1}",
            "Client": client_names[i % len(client_names)],
            "Tab": "fleet" if i < 4 else f"tab-{(i // 4) + 1}",
            "Directory": ensure_absolute_path(wt, "Worktree"),
        }
        for i, wt in enumerate(worktrees)
    ]
    manifest: dict[str, Any] = {"DefaultMode": "Jobs", "JobsLayout": layout}
    if update_repo:
        if not REPO_SLUG_RE.match(update_repo):
            raise ValueError("The UpdateRepo value is invalid.")
        manifest["UpdateRepo"] = update_repo
    else:
        manifest["UpdateRepo"] = DEFAULT_UPDATE_REPO
    manifest.update(clients)
    detected_ollama = find_ollama({})["Path"]
    if detected_ollama:
        manifest["Ollama"] = detected_ollama
    manifest["Jobs"] = jobs
    validate_manifest(manifest)
    manifest_path.parent.mkdir(parents=True, exist_ok=True)
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    return manifest


def update_source(manifest: dict[str, Any]) -> tuple[str, str, str]:
    # As Windows reads them ([string] of the field, then Trim): null, empty and white space mean the default. Any other value is
    # its text, so false is "False" and 0 is "0", and both are invalid.
    repo = powershell_text(manifest.get("UpdateRepo")).strip(GO_SPACE) or DEFAULT_UPDATE_REPO
    if not REPO_SLUG_RE.match(repo):
        raise ValueError("The UpdateRepo manifest field is invalid.")
    transport = powershell_text(manifest.get("UpdateTransport")).strip(GO_SPACE) or "https"
    if transport not in ("https", "gh"):
        raise ValueError("The UpdateTransport manifest field is invalid.")
    # Windows has no UpdatePathPrefix and reads none, so only text is a prefix here, and null is none.
    prefix = manifest.get("UpdatePathPrefix")
    return repo, transport, prefix if isinstance(prefix, str) else ""


def fetch_text(url: str, accept: str = "application/vnd.github+json") -> str:
    req = urllib.request.Request(url, headers={"User-Agent": "AgentFleet/2.1", "Accept": accept})
    with urllib.request.urlopen(req, timeout=20) as resp:
        data = resp.read(2 * 1024 * 1024 + 1)
        if len(data) > 2 * 1024 * 1024:
            raise RuntimeError("The Fleet update response is too large.")
        return data.decode("utf-8")


def update_json(text: str, invalid: str) -> dict[str, Any]:
    """json.loads of a JSON object, with the one-line error `invalid` for JSON that is nested too deeply (RecursionError)
    or that is not an object (a list or a string has no .get, so it ended in a traceback)."""
    try:
        value = json.loads(text)
    except RecursionError:
        raise RuntimeError(invalid) from None
    if not isinstance(value, dict):
        raise RuntimeError(invalid)
    return value


def run_self_update(install_root: Path, manifest: dict[str, Any]) -> dict[str, Any]:
    receipt_path = install_root / "installation.json"
    receipt = update_json(receipt_path.read_text(encoding="utf-8"), "The Fleet installation receipt is invalid.") if receipt_path.exists() else {"ReleaseVersion": "0.0.0"}
    repo, transport, prefix = update_source(manifest)
    if transport == "gh":
        head = subprocess.check_output(["gh", "api", "--hostname", "github.com", f"repos/{repo}/commits/main", "--jq", ".sha"], text=True, timeout=20).strip(GO_SPACE)
        rel_text = subprocess.check_output(["gh", "api", "--hostname", "github.com", f"repos/{repo}/contents/{prefix}release.json?ref={head}", "-H", "Accept:application/vnd.github.raw+json"], text=True, timeout=20)
    else:
        head = str(update_json(fetch_text(f"https://api.github.com/repos/{repo}/commits/main"), "The Fleet source commit is invalid.").get("sha", "")).strip(GO_SPACE)
        rel_text = fetch_text(f"https://api.github.com/repos/{repo}/contents/{prefix}release.json?ref={head}", "application/vnd.github.raw+json")
    if not COMMIT40_RE.match(head):
        raise RuntimeError("The Fleet source commit is invalid.")
    rel = update_json(rel_text, "The Fleet release metadata is invalid.")
    # Protocol 3 added Windows files to the list that the Windows updater downloads. This updater takes agent_fleet.py only,
    # so it accepts both, as Get-FleetUpdateFiles does. type() is int refuses a float such as 2.0, which in would take, and a bool.
    if type(rel.get("Protocol")) is not int or rel["Protocol"] not in UPDATE_PROTOCOLS or not VERSION_RE.match(str(rel.get("Version", ""))):
        raise RuntimeError("The Fleet release metadata is invalid.")
    cur_tuple = tuple(int(x) for x in str(receipt.get("ReleaseVersion", "0.0.0")).split("."))
    cand_tuple = tuple(int(x) for x in rel["Version"].split("."))
    if cand_tuple <= cur_tuple:
        return {"Result": "current", "Version": receipt.get("ReleaseVersion")}
    script_url = f"https://api.github.com/repos/{repo}/contents/{prefix}unix/agent_fleet.py?ref={head}"
    new_script = subprocess.check_output(["gh", "api", "--hostname", "github.com", f"repos/{repo}/contents/{prefix}unix/agent_fleet.py?ref={head}", "-H", "Accept:application/vnd.github.raw+json"], text=True, timeout=20) if transport == "gh" else fetch_text(script_url, "application/vnd.github.raw+json")
    target = install_root / "agent_fleet.py"
    backup = install_root / "agent_fleet.py.prev"
    if target.exists():
        backup.write_text(target.read_text(encoding="utf-8"), encoding="utf-8")
    fd, tmp_name = tempfile.mkstemp(dir=str(install_root), prefix=".agent_fleet.", suffix=".tmp")
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        handle.write(new_script)
    os.replace(tmp_name, target)
    receipt["PreviousVersion"] = receipt.get("ReleaseVersion")
    receipt["ReleaseVersion"] = rel["Version"]
    receipt["SourceCommit"] = head
    receipt_path.write_text(json.dumps(receipt, indent=2) + "\n", encoding="utf-8")
    return {"Result": "updated", "Version": rel["Version"], "SourceCommit": head}




def tmux_record_jobs(session: str, recorded: str) -> bool:
    """Record the job IDs of a session that Fleet created. False when the session is already gone.

    Limit: this is the list of the jobs that Fleet opened, with the jobs that a later launch added. A pane that closes
    later stays in it, so Fleet does not open that job again, and -Status still shows it as observed, until the session is killed.
    """
    proc = subprocess.run(["tmux", "set-option", "-t", tmux_window_target(session), FLEET_JOBS_OPTION, recorded], capture_output=True, text=True)
    if proc.returncode == 0:
        return True
    if tmux_has_session(session):  # the session is there, so this is a real failure
        raise TmuxStepError(proc.returncode, proc.args, proc.stdout, proc.stderr)
    return False  # a client that exits at once ends a session with one pane before this call


class TmuxStepError(subprocess.CalledProcessError):
    """A tmux call that failed. Its message holds the text that tmux wrote, which a captured call would otherwise lose."""

    def __str__(self) -> str:
        detail = (self.stderr or "").strip() or f"exit code {self.returncode}"
        return f"tmux {self.cmd[1]} failed: {detail}"


# The tmux options of a Fleet step that take a value. The pane command starts at the first argument that is no option.
TMUX_VALUE_OPTIONS = ("-F", "-t", "-n", "-c", "-s")


def tmux_target_index(argv: list[str]) -> int | None:
    """The index of the -t value among tmux's own options of this step, or None when it has no target.

    Only the options before the pane command count. A job's Args can hold -t, or a value that looks like a placeholder.
    """
    index = 1
    while index < len(argv) and argv[index].startswith("-"):
        if argv[index] == "-t":
            return index + 1
        index += 2 if argv[index] in TMUX_VALUE_OPTIONS else 1
    return None


def tmux_target_exists(target: str) -> bool:
    """True when tmux finds the session, window or pane that the target names. display-message would not do: it accepts a target that does not exist."""
    return subprocess.run(["tmux", "list-panes", "-t", target], capture_output=True, text=True).returncode == 0


def run_session_plan(
    session: str,
    commands: list[list[str]],
    step_jobs: list[str | None] | None = None,
    adding: bool = False,
    opened: list[str] | None = None,
) -> dict[str, str] | None:
    """Run the commands that open a session, or with adding the commands that add windows to a session that runs.

    With opened, each job whose pane has opened is appended to that list at once, so that a caller whose call raises, or
    is interrupted, still knows which panes exist.

    Each step that opens a pane prints the IDs of its window and pane (-P -F), and a later step names its target by them:
    {pane:JOB} and {window:JOB} in the plan stand for the pane that the step of JOB created and the window that holds it.
    Returns None when the session ended before the last of them. Otherwise it returns the jobs that did not open, each with
    the job whose client had exited at once, so that its pane was gone, and goes on with the rest of the plan. A step that
    fails for another reason raises. A step whose pane was never made, because the step of its source failed, did not open
    either, and names the same job.
    Limit: this sees only a client that has exited before the next tmux call that names its pane. With normal timing it
    exits a moment later, so Fleet does not report it here.
    """
    jobs = step_jobs or [None] * len(commands)
    made: dict[str, str] = {}
    unopened: dict[str, str] = {}
    for index, cmd in enumerate(commands):
        job = jobs[index]
        argv = list(cmd)
        owner = None
        target_at = tmux_target_index(argv)
        if target_at is not None:
            placeholder = PLACEHOLDER_RE.match(argv[target_at])
            if placeholder:
                owner = placeholder.group(2)
                if argv[target_at] not in made:
                    # The step that made it did not open, so this one cannot either.
                    if job:
                        unopened[job] = unopened.get(owner, owner)
                    continue
                argv[target_at] = made[argv[target_at]]
        proc = subprocess.run(["tmux", *argv], capture_output=True, text=True)
        if proc.returncode == 0:
            if job:
                window_id, pane_id = (proc.stdout.split() + ["", ""])[:2]
                if not (re.fullmatch(r"@[0-9]+", window_id) and re.fullmatch(r"%[0-9]+", pane_id)):
                    raise RuntimeError(f"tmux did not print the window and pane IDs of {job}: {proc.stdout!r}")
                # =SESSION:@WINDOW.%PANE: tmux refuses it when the pane is not in this session, as when the session has
                # ended and another tmux server has handed out the same IDs.
                made[pane_placeholder(job)] = f"{tmux_window_target(session)}{window_id}.{pane_id}"
                made[window_placeholder(job)] = f"{tmux_window_target(session)}{window_id}"
                if opened is not None:
                    opened.append(job)
            continue
        if index == 0 and not adding:
            raise TmuxStepError(proc.returncode, proc.args, proc.stdout, proc.stderr)
        if not tmux_has_session(session):
            return None  # the first client exited at once, or the session ended: there is no session to add a window or pane to
        if target_at is None or tmux_target_exists(argv[target_at]):  # the target is there, so this is a real failure
            raise TmuxStepError(proc.returncode, proc.args, proc.stdout, proc.stderr)
        if job and owner:
            unopened[job] = owner
    return unopened


def tmux_session_jobs(session: str) -> list[str] | None:
    """Return the job IDs that Fleet has recorded for the session, or None when they cannot be read.

    A session that Fleet created holds the jobs that it opened, and a later launch adds the jobs that it opened.
    """
    try:
        proc = subprocess.run(["tmux", "show-options", "-v", "-t", tmux_window_target(session), FLEET_JOBS_OPTION], capture_output=True, text=True)
    except OSError:
        return None
    recorded = proc.stdout.strip()
    if proc.returncode != 0 or not recorded:
        return None
    return [] if recorded == NO_JOBS_RECORDED else recorded.split(",")


def open_missing_jobs(session: str, missing: list[dict[str, Any]], opened: list[str] | None = None) -> dict[str, str] | None:
    """Open the jobs that a running session lacks: one new window for each of their tabs, laid out as in a new session.

    The result is that of run_session_plan, which names the jobs that did not open, or None when the session ended.
    """
    tabs: dict[str, list[dict[str, Any]]] = {}
    for job in missing:
        tabs.setdefault(job["Tab"], []).append(job)
    steps: list[tuple[list[str], str | None]] = []
    for tab_name, jobs in tabs.items():
        steps.extend(_build_tab_split_commands(session, tab_name, jobs, create_session=False))
    return run_session_plan(session, [command for command, _ in steps], [job_id for _, job_id in steps], adding=True, opened=opened)


def tmux_add_recorded_jobs(session: str, held: list[str], opened: list[str]) -> bool:
    """Add the jobs that this launch opened to the record of a running session. False when the session is already gone.

    held is the record that the launch read before it opened anything. The record is read again here, so that a job that
    another launch recorded in the meantime stays in it. Limit: two launches can still write between this read and the
    write that follows, and the later write wins.
    """
    current = tmux_session_jobs(session)
    base = held if current is None else current
    return tmux_record_jobs(session, ",".join([*base, *(name for name in opened if name not in base)]) or NO_JOBS_RECORDED)


def record_opened_after_failure(session: str, held: list[str] | None, opened: list[str]) -> None:
    """Record the jobs that opened before a launch failed or was interrupted, so that a later launch does not open them again.

    held is the record of a session that was already running, and None for a session that this launch created. It never
    raises: the caller is already raising the error that matters, and a record that cannot be made leaves the state as before.
    """
    if not opened:
        return  # no pane opened, so there is nothing that a later launch would open twice
    try:
        if held is None:
            tmux_record_jobs(session, ",".join(opened))
        else:
            tmux_add_recorded_jobs(session, held, opened)
    except Exception:
        pass


def print_session_ready(session: str) -> None:
    print(f"tmux session ready: {session} (attach with: tmux attach -t {session})")


def tmux_text(text: str) -> str:
    """The text as one tmux argument of display-message, after --.

    # starts a format and % starts a strftime conversion (%H is the hour), so each is doubled. A trailing ; would end the
    command, so a backslash goes before it.
    """
    text = text.replace("#", "##").replace("%", "%%")
    return text[:-1] + "\\;" if text.endswith(";") else text


def tmux_attach(action: str, session: str, notice: str = "") -> None:
    """Attach or switch to the session. A notice shows inside tmux for ten seconds, as tmux has no client before this.

    When tmux cannot attach (it has no terminal), the line that says how to attach by hand takes its place.
    """
    command = ["tmux", action, "-t", tmux_session_target(session)]
    message = ["display-message", "-d", "10000", "--", tmux_text(notice)]  # -- so that a notice that starts with - is no option
    if notice and action == "switch-client":
        # switch-client creates no client, and display-message with no -c takes the client that was active last on the
        # server, which may be another person's. So both commands name the client that is switched.
        who = subprocess.run(["tmux", "display-message", "-p", "#{client_name}"], capture_output=True, text=True)
        client = who.stdout.strip() if who.returncode == 0 else ""
        if client:
            command = ["tmux", action, "-c", client, "-t", tmux_session_target(session)]
            message = ["display-message", "-c", client, *message[1:]]
    if notice:
        # One tmux call, so that with attach-session the message goes to the client that this call creates.
        proc = subprocess.run([*command, ";", *message])
        # A tmux older than 3.2 rejects -d before it attaches, so the session still runs. A nonzero code
        # after a real attach (for example "[server exited]") leaves no session, and attaching again would fail.
        if proc.returncode == 0 or not tmux_has_session(session):
            return
    # A session that is gone (for example "[server exited]") cannot be attached by hand either.
    if subprocess.run(command).returncode != 0 and tmux_has_session(session):
        print_session_ready(session)


def launch_tmux(
    manifest: dict[str, Any],
    install_root: Path,
    job_id: str = "",
    profile: str = "",
    job_ids: list[str] | None = None,
    before_attach: Callable[[], str | None] | None = None,
) -> int:
    if not shutil.which("tmux"):
        raise RuntimeError("Agent Fleet on macOS/Linux requires tmux on PATH.")
    plan = build_launch_plan(manifest, install_root, job_id=job_id, profile=profile, job_ids=job_ids)
    notices: list[str] = []
    blocked = False
    ended: set[str] = set()

    def say(line: str) -> None:
        nonlocal blocked
        print(line)
        notices.append(line)
        blocked = True  # as on Windows, a selected job that did not open is a blocked launch, so the exit code says so

    def say_unopened(session: str, attempted: list[str], unopened: dict[str, str]) -> None:
        for exited in dict.fromkeys(unopened.values()):
            ids = ", ".join(name for name in attempted if unopened.get(name) == exited)
            say(f"{ids} did not open in tmux session {session}, because {exited} exited as soon as it started.")

    for session_plan in plan["Sessions"]:
        session = session_plan["SessionName"]
        planned = [job["Id"] for job in session_plan.get("Jobs", [])]
        if not tmux_has_session(session):
            opened: list[str] = []
            try:
                unopened = run_session_plan(session, session_plan["TmuxCommands"], session_plan.get("StepJobs"), opened=opened)
            except BaseException:  # a failed step, a missing ID or a Ctrl-C: the panes that opened are there, so they are recorded
                record_opened_after_failure(session, None, opened)
                raise
            held = [name for name in planned if name not in (unopened or {})]
            # The record holds the jobs that opened, so a later launch opens the others.
            if unopened is not None and (not planned or tmux_record_jobs(session, ",".join(held) or NO_JOBS_RECORDED)):
                say_unopened(session, planned, unopened)
                continue
            # The launch goes on with the other sessions. As for a job that was never opened, the exit code says it.
            say(f"tmux session {session} ended as soon as it started, so {', '.join(planned)} did not stay open.")
            ended.add(session)
            continue
        # A session that is still running keeps its panes. A job that was selected since then opens in a new window of it.
        held = tmux_session_jobs(session)
        missing = [job for job in session_plan.get("Jobs", []) if held is not None and job["Id"] not in held]
        if missing and plan.get("Layout") != "JobWindows":
            # The record holds IDs only, so a job that was renamed or removed since cannot be matched to its worktree, and a
            # job that names that worktree now would open next to the pane that still runs there. Fleet adds nothing.
            gone = [name for name in held or [] if name not in manifest_job_ids(manifest)]
            if gone:
                say(
                    f"tmux session {session} holds jobs that the manifest no longer lists ({', '.join(gone)}), so Fleet adds nothing to it. "
                    f"Close it (tmux kill-session -t {session}) and run agent-fleet again to open the selected jobs."
                )
                continue
            missing_ids = [job["Id"] for job in missing]
            added: list[str] = []
            try:
                unopened = open_missing_jobs(session, missing, opened=added)
            except BaseException:  # as for a new session: the panes that opened are recorded, and the error is the one raised
                record_opened_after_failure(session, held or [], added)
                raise
            opened = [name for name in missing_ids if name not in (unopened or {})]
            # The record gains the jobs that opened, as for a new session.
            if unopened is not None and tmux_add_recorded_jobs(session, held or [], opened):
                say_unopened(session, missing_ids, unopened)
                continue
            say(f"tmux session {session} ended before Fleet could add {', '.join(missing_ids)} to it.")
            ended.add(session)
            continue
        line = ""
        if missing:  # a JobWindows session holds the one job that its name says
            line = (
                f"tmux session {session} is already running without {', '.join(job['Id'] for job in missing)}. "
                f"Close it (tmux kill-session -t {session}) and run agent-fleet again to open them."
            )
        elif held is None and planned and plan.get("Layout") != "JobWindows":
            # An older Fleet recorded nothing, and a JobWindows session holds the one job that its name says.
            line = (
                f"tmux session {session} was started by an older Fleet, so Fleet cannot tell which selected jobs it holds. "
                f"Close it (tmux kill-session -t {session}) and run agent-fleet again to open them."
            )
        if line:
            say(line)
    # Attaching blocks until the person detaches, so work that must follow the sessions runs here.
    notice = before_attach() if before_attach is not None else None
    if notice:
        notices.append(notice)
    open_sessions = [s["SessionName"] for s in plan["Sessions"] if s["SessionName"] not in ended]
    if len(plan["Sessions"]) == 1:
        if not open_sessions:
            pass  # the line above says that it ended, and there is nothing to attach to
        elif has_terminal():  # tmux attach needs a terminal on both
            # The attach hides the lines printed above, so tmux shows them too.
            tmux_attach("switch-client" if os.environ.get("TMUX") else "attach-session", open_sessions[0], " ".join(notices))
        else:
            print_session_ready(open_sessions[0])
    elif open_sessions:
        print(f"tmux sessions ready: {', '.join(open_sessions)}")
    return 1 if blocked else 0  # the exit code says so after the attach


def format_ollama_line(launch: dict[str, Any]) -> str:
    ollama = launch["Services"]["Ollama"]
    host = f" ({ollama['Host']})" if ollama.get("Host") else ""
    return f"ollama serve: {ollama['State']}{host}"


def format_launch_line(launch: dict[str, Any]) -> str:
    remembered = ", remembered" if launch["DontAskAgain"] else ""
    selected = ", ".join(launch["SelectedJobs"]) or "no jobs"
    skipped = f"; skipped: {', '.join(launch['SkippedJobs'])}" if launch["SkippedJobs"] else ""
    return f"Launch selection ({launch['Selection']}{remembered}): {selected}{skipped}"


def format_launch_problem(launch: dict[str, Any] | None) -> list[str]:
    problem = (launch or {}).get("Problem") or ""
    return [f"Launch preferences: {problem}"] if problem else []


def status_text(value: Any) -> str:
    """A configured value as the status shows it: '-' when there is none, else its text, whatever type the manifest gave it."""
    return "-" if value is None or value == "" else str(value)


def format_status_row(row: dict[str, Any]) -> str:
    """The line of one job in the plain status."""
    git = row["Git"]
    git_txt = f"{status_text(git['Branch'])} ({git['DirtyCount']} dirty)" if git["State"] == "observed" else "unavailable"
    configured = row["Configured"]
    return f"{status_text(configured.get('Tab', 'fleet'))} / {status_text(row['Id'])}: {status_text(configured.get('Client'))} | tmux {row['Session']['State']} | git {git_txt}"


def format_status_watch(snap: dict[str, Any]) -> str:
    prof = f" [profile: {snap['Profile']}]" if snap.get("Profile") else ""
    lines = [
        f"Agent Fleet status{prof} | {snap['Result']} | {time.strftime('%H:%M:%S')}",
        f"{'TAB':<10} {'JOB':<10} {'CLIENT':<12} {'TMUX':<10} {'BRANCH':<24} {'DIRTY'}",
    ]
    for row in snap["Jobs"]:
        git = row["Git"]
        observed = git.get("State") == "observed"
        branch = status_text(git.get("Branch")) if observed else "-"
        if len(branch) > 23:
            branch = branch[:20] + "..."
        dirty = status_text(git.get("DirtyCount")) if observed else "-"
        configured = row["Configured"]
        lines.append(f"{status_text(configured.get('Tab', 'fleet')):<10} {status_text(row['Id']):<10} {status_text(configured.get('Client')):<12} {row['Session']['State']:<10} {branch:<24} {dirty}")
    cs = snap.get("ProviderSessions", {}).get("Claude", {})
    if cs.get("State") == "observed":
        lines.append(f"Claude sessions: {len(cs.get('Sessions', []))}")
    lines.append(format_launch_line(snap["Launch"]))
    lines.extend(format_launch_problem(snap["Launch"]))
    lines.append(format_ollama_line(snap["Launch"]))
    return "\n".join(lines)


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description="Agent Fleet cross-platform launcher (macOS/Linux tmux backend)")
    p.add_argument("--manifest", default="")
    p.add_argument("--install-root", default=str(default_install_root()))
    p.add_argument("--profile", default="")
    p.add_argument("--job", default="")
    p.add_argument("--print-plan", action="store_true")
    p.add_argument("--status", action="store_true")
    p.add_argument("--json", action="store_true")
    p.add_argument("--watch", action="store_true")
    p.add_argument("--interval", type=int, default=3)
    p.add_argument("--max-iterations", type=int, default=0)
    p.add_argument("--init", action="store_true")
    p.add_argument("--worktree", action="append", default=[])
    p.add_argument("--layout", choices=("SingleWindow", "JobWindows"), default="SingleWindow")
    p.add_argument("--update-repo", default="")
    p.add_argument("--new-worktree", default="")
    p.add_argument("--clean-worktree", default="")
    p.add_argument("--open-tab", action="store_true")
    p.add_argument("--tab-title", default="")
    p.add_argument("--allow-worktree-include", action="store_true")
    p.add_argument("--dry-run", action="store_true")
    p.add_argument("--force", action="store_true")
    p.add_argument("--repository", default="")
    p.add_argument("--base-ref", default=None)
    p.add_argument("--branch", default="")
    p.add_argument("--lock", action="store_true")
    p.add_argument("--dispatch", action="store_true")
    p.add_argument("--queue", action="store_true")
    p.add_argument("--client", default="")
    p.add_argument("--directory", default="")
    p.add_argument("--prompt", default="")
    p.add_argument("--model", default="")
    p.add_argument("--name", default="")
    p.add_argument("--thread", default="")
    p.add_argument("--message", default="")
    p.add_argument("--resume", action="store_true")
    p.add_argument("--update", action="store_true")
    p.add_argument("--rollback", action="store_true")
    p.add_argument("--select", action="store_true", help="Choose which jobs and services to launch, even when the choice is remembered.")
    return p.parse_args(argv)


def full_launch(manifest: dict[str, Any], install_root: Path, profile: str = "", force_select: bool = False) -> int:
    try:
        outcome = run_launch_selection(manifest, install_root, profile=profile, force_select=force_select)
    except ValueError as exc:
        # A job list that cannot launch is a user error: one line, no traceback.
        print(str(exc), file=sys.stderr)
        return 1
    except RuntimeError as exc:
        if not force_select or isinstance(exc, BUG_ERRORS):
            raise
        print(str(exc), file=sys.stderr)
        return 2
    if outcome["Result"] == "error":
        print(outcome["Message"], file=sys.stderr)
        return 1
    if outcome["Result"] == "cancel":
        print("Launch cancelled. Nothing was started.")
        return 0
    # No probe yet: the ollama endpoint is checked by start_services, after the sessions.
    launch = launch_summary(manifest, install_root, profile=profile, probe=False, chosen=outcome.get("Selection"))

    services_ran = False

    def start_services() -> str | None:
        # After the tmux sessions, so that a missing or slow server never holds them back.
        # Returns a notice for tmux to show after the attach has hidden these lines.
        nonlocal services_ran
        services_ran = True
        if not launch["Services"]["Ollama"]["Selected"]:
            return None
        result = start_ollama_server(manifest, resolve_state_dir(install_root, profile))
        if result["State"] == "unavailable":
            notice = f"Agent Fleet could not start ollama serve. {result['Message']}"
            print(notice, file=sys.stderr)
            return notice
        return None  # started or already running: nothing to say

    if not launch["SelectedJobs"]:
        if launch["Services"]["Ollama"]["Selected"]:
            start_services()
        else:
            print("Agent Fleet started nothing, because your saved choice selects no job and no service. Run agent-fleet --select to choose again.", file=sys.stderr)
        return 0
    try:
        return launch_tmux(manifest, install_root, profile=profile, job_ids=launch["SelectedJobs"], before_attach=start_services)
    except ValueError as exc:
        # Only the manifest checks raise ValueError, before any session opens: a user error, so one line.
        if not services_ran:
            start_services()
        print(str(exc), file=sys.stderr)
        return 1
    except Exception:
        # A job that fails to open must not keep the selected service from starting.
        if not services_ran:
            start_services()
        raise


def load_manifest(path: Path) -> dict[str, Any]:
    """The parsed manifest. A ValueError with one line says that it is missing or cannot be read, and why."""

    def unreadable(reason: str) -> ValueError:
        return ValueError(f"The Fleet manifest cannot be read: {path} ({reason})")

    try:
        manifest = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        raise ValueError(f"The Fleet manifest is missing: {path}") from None
    except OSError as exc:
        raise unreadable(exc.strerror or type(exc).__name__) from None
    except RecursionError:
        raise unreadable("the JSON is nested too deeply") from None
    except ValueError as exc:  # a JSON error, with its line and column, or bytes that are not UTF-8
        raise unreadable(str(exc)) from None
    if not isinstance(manifest, dict):
        raise unreadable("the JSON value is not an object")
    return manifest


def report_status_unavailable(message: str, install_root: Path, started: str, as_json: bool) -> int:
    """Report that the status cannot be collected, and return the exit code 2.

    With --json, stdout gets the failure document that Start-Fleet.ps1 prints on Windows, with the same fields.
    Otherwise stderr gets one line.
    """
    if as_json:
        failure = {
            "SchemaVersion": 2,
            "CollectionStartedAtUtc": started,
            "CollectionFinishedAtUtc": utc_now_text(),
            "Result": "unavailable",
            "Jobs": [],
            "Diagnostics": [{"Code": "status-unavailable", "Message": message, "Path": str(install_root)}],
            "ExitCode": 2,
        }
        print(json.dumps(failure, indent=2))
    else:
        print(f"Fleet status unavailable: {message}", file=sys.stderr)
    return 2


def run_status(args: argparse.Namespace, manifest: dict[str, Any], install_root: Path, profile: str) -> int:
    if args.watch:
        count = 0
        try:
            while True:
                count += 1
                snap = status_snapshot(manifest, install_root, job_id=args.job, profile=profile)
                print(format_status_watch(snap))
                if args.max_iterations > 0 and count >= args.max_iterations:
                    break
                time.sleep(max(1, min(60, args.interval)))
        except KeyboardInterrupt:
            pass  # Ctrl-C ends the watch, as Q does on Windows. Every view that was printed observed the status, so the code is 0.
        return 0
    snap = status_snapshot(manifest, install_root, job_id=args.job, profile=profile)
    if args.json:
        print(json.dumps(snap, indent=2))
    else:
        for row in snap["Jobs"]:
            print(format_status_row(row))
        print(format_launch_line(snap["Launch"]))
        for line in format_launch_problem(snap["Launch"]):
            print(line)
        print(format_ollama_line(snap["Launch"]))
    return 0


# A refusal or a failed tool call is one line, not a Python traceback: these are the error types that Fleet raises for a
# user fault or for a tool that failed (tmux, git, the file system, a timeout). SubprocessError covers a timeout and a
# nonzero exit. A RecursionError that the JSON readers do not convert, or a NotImplementedError, is a RuntimeError that only a bug
# raises, so it keeps its traceback. Limit: a ValueError, a RuntimeError or an OSError that a bug raises prints as one line too,
# because Fleet raises all three for user faults.
ONE_LINE_ERRORS = (RuntimeError, ValueError, OSError, subprocess.SubprocessError)
BUG_ERRORS = (RecursionError, NotImplementedError)


def main(argv: list[str] | None = None) -> int:
    try:
        return run_main(argv)
    except BUG_ERRORS:
        raise
    except ONE_LINE_ERRORS as exc:
        print(str(exc) or type(exc).__name__, file=sys.stderr)
        return 1


def run_main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    if args.select:
        conflicts = [
            flag
            for flag, on in (
                ("--print-plan", args.print_plan), ("--status", args.status), ("--job", bool(args.job)), ("--init", args.init),
                ("--new-worktree", bool(args.new_worktree)), ("--clean-worktree", bool(args.clean_worktree)), ("--rollback", args.rollback),
                ("--open-tab", args.open_tab), ("--update", args.update), ("--dispatch", args.dispatch), ("--queue", args.queue),
            )
            if on
        ]
        if conflicts:
            print(f"--select only applies to a full launch and cannot be combined with {', '.join(conflicts)}.", file=sys.stderr)
            raise SystemExit(2)
    if args.watch and not args.status:
        raise SystemExit("--watch requires --status.")
    if args.watch and args.json:
        raise SystemExit("--watch cannot be combined with --json.")
    install_root = Path(args.install_root)
    profile = validate_profile_name(args.profile)
    manifest_path = resolve_manifest_path(args.manifest, install_root, profile)
    status_started = utc_now_text()
    # The parser leaves --base-ref None when it was not given (in any spelling), and --clean-worktree needs to tell the two apart.
    base_ref = "main" if args.base_ref is None else args.base_ref

    if args.init:
        manifest = init_manifest(manifest_path, args.worktree, layout=args.layout, update_repo=args.update_repo)
        print(json.dumps({"Result": "initialized", "Manifest": str(manifest_path), "Jobs": len(manifest["Jobs"])}, indent=2))
        return 0
    if args.new_worktree:
        # As on Windows, no manifest is no copy list, but a manifest that is there and cannot be read is refused.
        manifest_ops = load_manifest(manifest_path) if manifest_path.is_file() else None
        repo = os.getcwd() if blank(args.repository) else args.repository
        created = new_worktree(repo, args.new_worktree, base_ref=base_ref, branch=args.branch, lock=args.lock, manifest=manifest_ops, allow_worktree_include=args.allow_worktree_include)
        print(json.dumps(created, indent=2))
        return 0
    if args.clean_worktree:
        if manifest_path.is_file():
            # As on Windows: a manifest that cannot be read would drop the protection of the worktrees that it lists, so it is refused.
            load_manifest(manifest_path)
        # Only a base ref that was given is a merge target: with none, a worktree is cleaned on its own state.
        cleaned = clean_worktree(args.clean_worktree, install_root, base_ref=args.base_ref or "", dry_run=args.dry_run, force=args.force, manifest_path=manifest_path)
        print(json.dumps(cleaned, indent=2))
        return 0
    if args.rollback:
        target = install_root / "agent_fleet.py"
        backup = install_root / "agent_fleet.py.prev"
        if not backup.exists():
            raise RuntimeError("No previous Unix Agent Fleet runtime is available for rollback.")
        target.write_text(backup.read_text(encoding="utf-8"), encoding="utf-8")
        print("Rolled back Unix Agent Fleet runtime.")
        return 0

    try:
        manifest = load_manifest(manifest_path)
    except ValueError as exc:
        # A manifest that is missing or cannot be read is a user fault: one line, no traceback (main prints it). The modes above read it
        # themselves (--new-worktree and --clean-worktree take no manifest that is not a file), --init writes it and --rollback does not read it.
        if args.status:
            return report_status_unavailable(str(exc), install_root, status_started, args.json)
        raise
    if args.open_tab:
        opened = open_tab(manifest, install_root, args.client, directory=args.directory, repository=args.repository, branch=args.branch, base_ref=base_ref, tab_title=args.tab_title, lock=args.lock, allow_worktree_include=args.allow_worktree_include, profile=profile, manifest_path=manifest_path)
        print(json.dumps(opened, indent=2))
        return 0
    if args.update or args.dispatch or args.queue:
        if args.update:
            result = run_self_update(install_root, manifest)
        elif args.dispatch:
            result = dispatch_task(manifest, install_root, args.client, args.directory, args.prompt, args.model, args.name, profile=profile)
        else:
            result = queue_message(manifest, args.thread, args.message, resume=args.resume)
        print(json.dumps(result, indent=2))
        return 0
    if args.print_plan:
        if args.job:
            plan = build_launch_plan(manifest, install_root, job_id=args.job, profile=profile)
            plan["Launch"] = None  # a single job ignores the saved selection, and the key is always there
        else:
            launch = launch_summary(manifest, install_root, profile=profile)
            plan = build_launch_plan(manifest, install_root, profile=profile, job_ids=launch["SelectedJobs"])
            plan["Launch"] = launch
        print(json.dumps(plan, indent=2))
        return 0
    if args.status:
        try:
            return run_status(args, manifest, install_root, profile)
        except BUG_ERRORS:
            raise
        except ONE_LINE_ERRORS as exc:  # a job list that cannot launch, or a tool that failed: the README says that the status is unavailable
            return report_status_unavailable(str(exc) or type(exc).__name__, install_root, status_started, args.json)
    if args.job:
        return launch_tmux(manifest, install_root, job_id=args.job, profile=profile)
    return full_launch(manifest, install_root, profile=profile, force_select=args.select)


if __name__ == "__main__":
    raise SystemExit(main())
