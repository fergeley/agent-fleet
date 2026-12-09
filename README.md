# Agent Fleet

Agent Fleet is a thin, native multi-agent workspace launcher and coordinator for **Windows** (Windows Terminal + PowerShell 7), **macOS**, and **Linux** (`tmux`).

Unlike heavy Electron or custom-TUI wrappers, Agent Fleet stays out of your way:
- **Zero Electron, zero background daemon, zero custom PTY replacement.**
- Opens **Claude Code** (`claude agents`) and **Codex CLI** (`codex agents`) directly into their native multi-session dashboards.
- Opens **OpenCode** (`opencode`, which supports multi-session CLI tabs) and **Google Antigravity** (`agy`) side-by-side in isolated Git worktrees, with multi-tab `SingleWindow` support so extra Antigravity worktrees fit cleanly in one window.

## Quick start (Windows)

Requirements: Windows 10/11, PowerShell 7 (`pwsh`), Windows Terminal (`wt`), Git, and one or more supported CLIs.

One-line bootstrapper (fetches the pinned commit and verifies the files listed in `release.json` by SHA-256 before execution):

```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/fergeley/agent-fleet/main/install.ps1))) -Init -AddToPath -EnableStartup
```

`Start-Fleet.ps1`, `FleetUpdate.ps1`, and `Install-AgentFleet.ps1` come from the same pinned commit but are not in the `release.json` digest list.

Or install from a local clone:

```powershell
git clone https://github.com/fergeley/agent-fleet.git
cd agent-fleet
.\Install-AgentFleet.ps1 -Init -AddToPath -EnableStartup
```

To migrate an existing `manifest.json` and replace earlier launchers/shortcuts:

```powershell
.\Install-AgentFleet.ps1 -ImportManifest "C:\path\to\existing\manifest.json" -ForceTakeover -AddToPath -EnableStartup
```

## Quick start (macOS and Linux)

Requirements: `python3` (3.9+), `git`, and `tmux`.

```sh
git clone https://github.com/fergeley/agent-fleet.git
cd agent-fleet
./unix/install.sh --init --worktree /path/to/wt1 --worktree /path/to/wt2
```

Add `~/.local/bin` to your `PATH`, then run `agent-fleet` (or `fleet`).

A macOS or Linux install from before 2.4.0 cannot update itself to 2.4.0: its updater refuses release protocol 3 and says "The Fleet release metadata is invalid." Run `git pull` in your clone, then run `./unix/install.sh` again.

## Manifest configuration (`manifest.json`)

```json
{
  "DefaultMode": "Jobs",
  "JobsLayout": "SingleWindow",
  "UpdateRepo": "fergeley/agent-fleet",
  "WorktreeCopyFiles": [".env"],
  "AllowWorktreeInclude": false,
  "TabColors": { "hub": "#1e66f5", "agy": "#40a02b" },
  "PowerShell": "C:\\Program Files\\PowerShell\\7\\pwsh.exe",
  "Terminal": "C:\\Users\\you\\AppData\\Local\\Microsoft\\WindowsApps\\wt.exe",
  "Codex": "C:\\Users\\you\\AppData\\Local\\Programs\\OpenAI\\Codex\\bin\\codex.exe",
  "Claude": "C:\\Users\\you\\.local\\bin\\claude.exe",
  "Antigravity": "C:\\Users\\you\\AppData\\Local\\agy\\bin\\agy.exe",
  "Ollama": "C:\\Users\\you\\AppData\\Local\\Programs\\Ollama\\ollama.exe",
  "OllamaEnv": { "OLLAMA_HOST": "127.0.0.1:11434" },
  "Jobs": [
    { "Id": "job-1", "Tab": "hub", "Client": "Codex", "Directory": "C:\\worktrees\\wt-1" },
    { "Id": "job-2", "Tab": "hub", "Client": "Claude", "Directory": "C:\\worktrees\\wt-2", "Args": ["agents"], "Env": { "CLAUDE_CODE_EFFORT": "high" } },
    { "Id": "job-3", "Tab": "agy", "Client": "Antigravity", "Directory": "C:\\worktrees\\wt-3" },
    { "Id": "job-4", "Tab": "agy", "Client": "Antigravity", "Directory": "C:\\worktrees\\wt-4" }
  ]
}
```

- `Tab` groups jobs into up to 4 tabs (max 4 panes per tab, 16 jobs total) inside one `SingleWindow` Windows Terminal window or `tmux` session. Omitting `Tab` uses the default `"fleet"` tab.
- `TabColors` optionally assigns `#RRGGBB` tab colors in Windows Terminal.
- A job `Env` maps variable names to string values for the client of that job. A value of `""` removes the variable from the client's environment, on every platform and PowerShell version.
- `WorktreeCopyFiles` copies listed gitignored regular files (for example `.env`) from the main repository root into new worktrees created by `-NewWorktree` or `-OpenTab`. Never overwrites existing files, rejects traversal/symlinks/`.git/`, and enforces a 10 MiB / 64-file limit.
- Set `"AllowWorktreeInclude": true` (or pass `-AllowWorktreeInclude`) to also read relative file paths from a repository `.worktreeinclude` file.
- A semicolon can end a command in the terminal. On Windows, Fleet refuses it in a job `Directory`, and in the directory, title, client path and arguments of `-OpenTab`, because Windows Terminal reads it as a command separator. On macOS and Linux, tmux reads an argument that ends with `;` as the end of its command, so Fleet refuses the same fields with one line. It also refuses a job `Args` entry, `Env` value or client path that ends with `;`, and a job `Env` key that ends with `;` or starts with `-`, because `env` reads such a key as an option or tmux reads it as a separator. On both systems Fleet refuses a NUL character in a job `Directory`, a job `Args` entry, and a job `Env` key or value. Fleet checks these before it opens any window or tmux session or creates a worktree. A job that the launch selection skips is not checked. A selected `ollama serve` can still start. A NUL character in `OllamaEnv` does not stop the launch: it makes `ollama serve` unavailable, with a note, and the jobs still open. On macOS and Linux, tmux runs a client that has no arguments through a shell, so Fleet starts it through `env` instead, as it does for a job with `Env`. Fleet therefore refuses a client path that contains `=` in those two cases, because `env` would read it as a variable.
- `Ollama` and `OllamaEnv` are optional. They configure the headless `ollama serve` that the launch selector can start. `Ollama` is an absolute path to `ollama.exe` (`ollama` on macOS and Linux) with printable ASCII characters only and no `"` or `%`. `OllamaEnv` maps variable names to string values. Do not put keys or tokens in it: `-Init` writes only the path that it detects. A value that looks like a date, such as `2025-01-01T10:00:00`, stays as written on PowerShell 7.5 or later. On PowerShell 7.0 to 7.4 the JSON reader turns it into a date, so Fleet refuses it as a value that is not a string.

## Commands

- `agent-fleet` (`fleet`): Open or focus your configured workspace window(s). In an interactive session it first asks which jobs and services to start (see [Choosing what to launch](#choosing-what-to-launch)).
- `agent-fleet -Select` (`--select` on macOS and Linux): Show the launch selector again, also after you chose "Do not ask again", then launch with the new choice.
- `agent-fleet -Profile <name>`: Launch or manage an isolated workspace profile (`profiles/<name>/manifest.json`).
- `agent-fleet -PrintPlan`: Inspect resolved tabs, worktrees, client args, and commit SHAs without launching.
- `agent-fleet -Status [-Json | -Watch [-IntervalSeconds 3]]`: Inspect window/`tmux` state, Git branch/dirty counts, and live `claude agents --json --all` sessions. When the status cannot be collected, for example because the manifest is missing, cannot be read, or holds a job list that cannot launch, `-Status` exits with 2. Without `-Json` it prints `Fleet status unavailable: ` and the reason on one line (on macOS and Linux, on stderr). With `-Json` it prints one failure document on stdout, with the same fields on both platforms: `SchemaVersion` 2, `Result` `unavailable`, no `Jobs`, `ExitCode` 2, and the reason in `Diagnostics`. On Windows, when an open window still runs a client that differs from the manifest, the line shows `(live: ...)` and a relaunch hint.
- `agent-fleet -NewWorktree <path> -Repository <repo> [-Branch <name>] [-Lock]`: Create an isolated Git worktree and copy configured untracked env files. Omit `-Branch` for a detached worktree.
- `agent-fleet -OpenTab -Client Antigravity -Repository <repo> -Branch <name> [-TabColor #40a02b]`: Create a worktree if needed and open an ad-hoc tab inside the live Agent Fleet window.
- `agent-fleet -CleanWorktree <path> [-DryRun] [-Force]`: Safely unlock and remove an unused linked worktree after verifying it is not the main repo, not configured in Agent Fleet, not CWD, clean, and merged/pushed.
- `agent-fleet -Dispatch -Client Claude|Codex -Directory <dir> -Prompt "<task>"`: Start a background session (`claude --bg` or `codex exec --json`). Codex reads the prompt from standard input on every platform, so a prompt such as `--help` or `review` stays a prompt. A Claude prompt cannot start with `-`. The manifest must name the client program file (`.exe`), not a `.cmd` shim, because `cmd.exe` would parse the prompt again.
- `agent-fleet -Queue -Thread <id-or-name> -Message "<text>" [-Resume]`: Queue a follow-up instruction (`codex queue`).
- `agent-fleet -Update` / `-Rollback` / `-AutoUpdate On|Off`: Manage runtime updates over public GitHub HTTPS (Protocol 3). On Windows, Fleet verifies the SHA-256 of each runtime file against `release.json`. On macOS and Linux, `--update` downloads `agent_fleet.py` without a hash check. On Windows, `-Rollback` selects the version that ran before the current one and turns automatic updates off. It does not change `Start-Fleet.ps1`, `FleetUpdate.ps1` or the notification files of the installation. With the `Start-Fleet.ps1` and `FleetUpdate.ps1` of 2.4.1, an update, `-Rollback`, `-AutoUpdate` and an installation wait for each other, also across profiles. The daily check does not wait: while one of them runs, it skips and the next launch checks again. `-Update` and the daily update do not replace those two files, so an installation that updated itself gets this only when you install Agent Fleet again.
- `agent-fleet -Arrange`: Move the open job windows back to their tiles, or the shared window back to the monitor under the pointer.
- `agent-fleet -Job <id> -ResetPending`: Clear the pending launch of one job. Run it only when no window or client of that launch is still running.
- `agent-fleet -InstallNotifications`, `-TestNotifications`, `-StatusNotifications`, `-MuteNotifications`, `-UnmuteNotifications`, `-UninstallNotifications`: Manage the optional per-provider notification sounds.

## Choosing what to launch

Before a full launch, Agent Fleet shows a small dialog on Windows, or a numbered prompt in the terminal on macOS and Linux. It lists:

- One checkbox for each configured job, with its `Id` and `Client`. The boxes start from your last choice. A job that you added to the manifest after that choice starts checked.
- **Start headless ollama serve**, under background services. It is unavailable, with a short note, when Fleet finds no `ollama.exe` (`ollama` on macOS and Linux) that it can start. When the manifest sets `Ollama`, Fleet uses only that path. Otherwise it looks on `PATH`, then in `%LOCALAPPDATA%\Programs\Ollama`. On macOS and Linux it looks on `PATH` only. The path must use printable ASCII characters only. While it is unavailable, a saved choice to start it shows as checked, and you can uncheck it, which saves the choice as off. You cannot check it while it is unavailable, so a saved choice of off stays off. If you leave a saved "on" checked, it stays saved as on and starts again when Fleet finds ollama. Once Fleet finds ollama, the box follows what you choose.
- **Do not ask again (remember my choices)**.

Select **Launch** to start the checked items, or **Cancel** to stop. Cancel exits with 0 and opens nothing. Fleet saves each choice in `launch-preferences.json` next to `installation.json` (`profiles/<name>/launch-preferences.json` for a profile). The file is local to the installation and is not part of a release. When "Do not ask again" is checked, later launches use the saved choice without the dialog. Run `agent-fleet -Select` to show the dialog again and change the choice or clear "Do not ask again".

Fleet asks only when it can:

- Only a full launch asks. `-Status`, `-PrintPlan`, `-Arrange`, `-ResetPending`, `-Dispatch`, `-Queue`, `-Update`, `-UpdateStatus`, `-AutoUpdate`, `-Rollback`, `-NewWorktree`, `-CleanWorktree`, `-OpenTab`, the notification commands and `-Job <id>` never ask. `-Job <id>` opens that job and ignores the saved choice.
- A session that is not interactive never asks. Examples are a service, a CI run (`CI` is set), a shell started with `-NonInteractive`, and an agent's shell with redirected input. On macOS and Linux, a shell whose output is redirected also counts, because the prompt needs the terminal. It uses the saved choice, or every job when there is none. `-Select` in such a session fails with a message.
- Fleet sees `-NonInteractive` only when that shell runs `Start-Fleet.ps1` itself. Only that script asks: it passes `-SelectLaunch` to `Fleet.ps1`, and `Fleet.ps1` run without `-SelectLaunch` never asks. The `agent-fleet` and `fleet` commands of Windows start a new `pwsh`, so through them Fleet cannot see that the calling shell was started with `-NonInteractive`, and a session with a console asks. A script that runs `agent-fleet` should redirect its input, which Fleet does see: in a `cmd` batch script, `call agent-fleet < NUL` (a batch file that is called without `call` never returns to its caller), and in PowerShell, `$null | agent-fleet`. It can also use `-Job <id>`, which never asks. On macOS and Linux, Fleet reads no such flag. It checks the terminal and `CI`, which the launcher passes on, so a script there also redirects its input (`agent-fleet < /dev/null`) or uses `--job`.
- The dialog runs before Fleet takes its launch lock. While the dialog is open, `-Status`, `-Dispatch` or `-Arrange` in another shell do not wait for it. The launch applies the choice that the dialog returned, and does not read `launch-preferences.json` again, so a save by another Fleet command in the meantime does not change which jobs open. Later launches use the file.
- A launch from the Startup shortcut shows the dialog too, because it runs in your desktop session. Check "Do not ask again" to start without it.
- The dialog needs the `Start-Fleet.ps1` of 2.4.0 or later. `-Update` and the daily update replace the runtime but not `Start-Fleet.ps1`, so install Agent Fleet again with the bootstrapper or `Install-AgentFleet.ps1` to get the dialog and `-Select`. Until then, every launch opens every job.
- When you select more jobs while Fleet windows are still open, Windows opens the new jobs in their own windows. Each new window takes a tile of the screen, over the shared window, which fills the screen. `-Arrange` keeps this layout. To get one shared window again, close the Fleet windows and run `agent-fleet`. A window that holds only jobs that you removed from the manifest does not count here, so it does not stop a new shared window. On macOS and Linux, a running SingleWindow tmux session keeps its panes, and the selected jobs that it does not hold open in a new tmux window of it, named for their tab, with the same split and layout as in a new session (one window for each tab among them). This also covers `--job <id>` for a job that the session does not hold. `--job` refuses a manifest in which two jobs name the same directory, before any tmux step, as a launch selection does for the jobs that it skips. The check compares every pair of jobs, by the directories that the manifest names now, as text. The check reads only the manifest, not the directories in which jobs already run, so it cannot see an edit of the manifest while jobs run: a job that you rename, or move to another directory while another job takes its old one, can put two agents into one worktree, on Windows too. Close the running sessions before you rename or move a job. When a launch would add a job to a running session that holds a job that the manifest no longer lists, Fleet adds nothing to it, names that job, and exits with 1. Close the session and run `agent-fleet` again. Where Windows focuses an open job for `-Job`, Fleet opens nothing for a job that the session already holds. A session that only `-OpenTab` created holds no job, so every selected job opens in it. When an older Fleet started the session, Fleet cannot tell which jobs it holds, so it opens nothing in it and says so. The launch then exits with 1. Close the session and run `agent-fleet` again to open them. Fleet records the jobs that it opened, and the jobs that a later launch added, so a job whose pane you closed later still counts as held. If a step fails, or Ctrl-C stops the launch, after some panes opened, Fleet records those panes before it stops, so a later launch does not open them again. Two rare cases stay open: a tmux step that succeeds but prints no pane ID is an error, and its pane is not recorded, and a Ctrl-C that arrives during the tmux call that opens a pane can leave that pane unrecorded. A later launch then opens that job again. Fleet takes no launch lock on macOS and Linux, so two launches that run at the same moment can open the same job twice. Two launches that add different jobs at the same moment can also overwrite each other's record. Fleet reads the record again just before it writes, so only that last moment is open. A job that lost its place in the record shows as `absent` in `-Status` while its pane runs, and the next launch opens it again. If the session ends while Fleet adds jobs to it, Fleet says so and exits with 1. A client that exits at once does not stop the launch. Fleet does not watch a client after it starts it, so it sees the exit only when it has happened before Fleet's next tmux call. Then it reports the jobs that did not open and exits with 1. If the client ended its whole session, Fleet reports every job of that session and goes on with the other sessions. If it ended only its own window or pane, the next step that opens a pane from it finds the pane gone. Fleet then names the job that exited, reports the jobs that did not open because of it, goes on with the rest of the plan, and records the jobs that it opened. Fleet names every window and pane by the ID that tmux gave it, so `base-index`, `pane-base-index` and `renumber-windows` do not change where a job opens. Usually the client exits a moment after that call, so Fleet does not report it at launch. `-Status` then shows the job as `observed` while its session runs, because the record is the list of the jobs that Fleet opened, and as `absent` only when its session has ended. A job that was opened and ended later stays in the record, as above.
- When the saved choice no longer selects any job or service, for example because you removed the selected job from the manifest, Fleet asks again even if "Do not ask again" is checked. A session that cannot ask opens nothing and tells you to run `agent-fleet -Select`.

`-PrintPlan` shows the saved choice: the plan lists only the selected jobs, and its `Launch` section lists `SelectedJobs`, `SkippedJobs` and the state of `ollama serve`. `-Status` and `-Status -Json` report the same `Launch` section. When `launch-preferences.json` cannot be read, `Launch.Problem` says why, and a launch uses every job until you choose again. The other fields of the status JSON did not change. On Windows, the launch result marks each job that you did not select as `skipped`. On macOS and Linux, `-Status` shows a job that the running tmux session does not hold as `absent`. A job whose pane you closed after it opened is still `observed`, because the record is the list of the jobs that Fleet opened. For a session that an older Fleet started, `-Status` shows each job as `observed`. On macOS and Linux, `-PrintPlan` lists the tmux steps of each session. It does not look at tmux, so it lists the steps of a new session even when a launch would add the missing jobs to a session that runs, in new windows. A step that splits a pane names its target as `{pane:<job>}`, and `select-layout` names `{window:<job>}`. A `new-window` step names the session (`=<session>:`) and `new-session` has no target. tmux gives the pane and window IDs when the steps run, and Fleet fills them in then: `{pane:<job>}` becomes `=<session>:@<window>.%<pane>` and `{window:<job>}` becomes `=<session>:@<window>`, so tmux refuses an ID that is not in that session.

## Headless ollama serve

Local Ollama clients, such as OpenCode, need an Ollama server. The Windows tray app (`ollama app.exe`) also runs an hourly updater that can download installers of about 1.9 GB and use about 4.4 GB of memory with no model loaded. Headless `ollama serve` uses about 30 MB when idle. Agent Fleet can start the headless server for you, so that you can remove `ollama app.exe` from Windows Startup.

When you select **Start headless ollama serve**, each full launch does this after it opens the job windows:

1. It reads the address from `OLLAMA_HOST`: first from `OllamaEnv`, then from the environment of the shell, else `127.0.0.1:11434`. It reads the value as Ollama does. Quotes around the value are ignored. A missing or invalid port means the default port: 80 for `http://`, 443 for `https://` and for the bare value `ollama.com`, otherwise 11434. A wildcard address such as `0.0.0.0` or `::` is checked on `127.0.0.1`. Port 0 asks Ollama for a random port, which Fleet cannot check, so Fleet does not start a server for it.
2. When a server already listens on that address, it starts nothing. The state is `already-running`. A server that takes longer than 5 seconds to listen, or two launches at the same moment, can make Fleet start a second server. The second one stops at once because the address is in use. Fleet then probes again. It reports `already-running` only when a server still listens, and `unavailable` when none does, because the answer was then its own server, which stopped.
3. Otherwise it starts `ollama serve` without a window (a hidden window on Windows, a new session on macOS and Linux) and waits up to 5 seconds for it to listen. The state is `started`. Its working directory is the folder of `ollama.exe` (`ollama` on macOS and Linux). The server gets the environment of the shell that ran `agent-fleet`, plus `OllamaEnv`. A name that `OllamaEnv` gives as an empty string is removed from the server's environment, on every platform. On macOS and Linux it writes its output to `ollama-serve.log` in the state folder.
4. When Fleet cannot start it, for example because `ollama.exe` is missing, the state is `unavailable`. The launch of the job windows is not affected and the exit code does not change. A launch from a terminal shows a warning. A launch from the desktop or Startup shortcut shows a notice. When a job is also blocked, that one notice tells about both.

Fleet never stops `ollama serve`. Closing the Terminal windows does not end it. To stop it, end `ollama.exe` in Task Manager, or run `pkill -f "ollama serve"` on macOS and Linux.

The `ollama serve` state is one of `disabled` (not selected), `already-running`, `started` or `unavailable`. `-PrintPlan` and `-Status` do not start the server, so they report `not-running` when the server is selected and nothing listens. Fleet checks the address only when the server is selected, so a launch without Ollama does not wait for the check.

## Notification sounds

Agent Fleet can play an event-first sound when a client finishes, needs permission, asks a question, or reports an error. Each event has one motif. Each provider has a tone, so you hear what happened first and which agent second. The feature is opt-in and Windows-only.

```powershell
agent-fleet -InstallNotifications
agent-fleet -TestNotifications
agent-fleet -StatusNotifications
agent-fleet -MuteNotifications
agent-fleet -UnmuteNotifications
agent-fleet -UninstallNotifications
```

The installer merges hooks into the user configuration for Claude Code, Codex, Antigravity, and OpenCode. It backs up each file and writes a receipt under `%LOCALAPPDATA%\AgentFleet\notifications`. Uninstall restores the original file when you have not edited it since installation; otherwise it removes only the Fleet settings and keeps your edits. If a backup is missing, it removes the Fleet hooks instead of deleting the file.

- **Claude Code**: `Stop` plays `done`; `Notification` with `permission_prompt` plays `permission`; `Notification` with `idle_prompt` plays `attention`; `StopFailure` plays `error`. The idle prompt is not a real question, so it uses the attention fallback.
- **Codex**: `Stop` plays `done`; `PermissionRequest` plays `permission`. Codex requires you to review and trust the hooks once with `/hooks`. Codex has no question or error hook.
- **Antigravity**: a `fleet-notify` hook entry with `PreToolUse` for `ask_permission|ask_question` and `Stop`. The wrapper reads the tool name and plays `permission` or `question`. The Stop hook plays `error` when the payload contains an error. Restart Antigravity after installation.
- **OpenCode**: the built-in `attention` settings in `~/.config/opencode/cli.json` (or `tui.json` on older builds). It plays `done`, `permission`, `question`, `error`, and `subagent_done` from the same event motifs. Re-run `-InstallNotifications` after changing the matrix or a local override. OpenCode applies its own focus and timing behavior; Fleet's `Focus` and `Coalesce` settings apply to the hook-based clients.

The shipped `notifications.json` holds `Events`, `Tones`, `Fallback`, `Focus`, and `Coalesce`. The tone names are `bell`, `pluck`, `marimba`, `glass`, and `neutral`. The notifier synthesizes short WAV files from note pairs and caches them under `%LOCALAPPDATA%\AgentFleet\notifications\sounds`. No audio files ship in the release. `notifications.json` is replaced on update. Add `notifications.local.json` in the same folder to override it; that file is preserved.

A local override can change the top-level `Events` or `Tones`, or set a provider or job entry. An entry can be a sound path, or an object with `Tone` and event values:

```json
{
  "Tones": { "Claude": "marimba" },
  "Events": { "done": { "Notes": [[523.25, 110], [783.99, 420]], "Gain": 0.55 } },
  "Claude": { "permission": "C:\\sounds\\approve.wav" }
}
```

The precedence is job override, provider override, top-level event, fallback. A job entry applies only to a hook-based client; OpenCode uses the provider and event settings. `notifications.local.json` also accepts `"muted": true`. The default `Focus` policy skips `done` and `subagent_done` while Windows Terminal, OpenConsole, conhost, WezTerm, Alacritty, Tabby, or Hyper is in front. It plays them when one of those terminals is not in front. A terminal host outside that list, such as the VS Code integrated terminal, is not recognized. `permission`, `question`, `attention`, and `error` always play. The default `Coalesce` window is 2 seconds for `done`, 0.6 seconds for `permission` and `question`, 0.8 seconds for `attention`, and none for `error` or `subagent_done`. `-Force` bypasses mute, focus, and coalesce.

`-MuteNotifications` writes the local mute flag and also sets OpenCode `attention.sound` to `false`. `-UnmuteNotifications` restores the original OpenCode value when the file still has the muted value, and leaves a different value alone.

The notifier plays sounds only by default. Pass `-Toast` to show a silent Windows toast with the job name and a short message; the toast never steals focus.

Set `CLAUDE_CONFIG_DIR`, `CODEX_HOME`, or `XDG_CONFIG_HOME` as persistent user environment variables before installing. Fleet panes start with the sign-in environment, so a variable set only in the current shell will not reach the client.

Each Jobs pane receives `FLEET_CLIENT`, `FLEET_JOB_ID`, and `FLEET_NOTIFY`. A named profile also receives `FLEET_PROFILE`. `-OpenTab` starts from the sign-in environment and does not receive these variables. `-Dispatch` inherits the calling shell's environment, so it receives any Fleet variables that are already there. In every case the client hooks still use the provider tone. A client outside Fleet can call the notifier directly:

```powershell
& "$env:LOCALAPPDATA\AgentFleet\notifications\FleetNotify.ps1" -Client Custom -Event attention -Message "Build failed"
```

The notifier exits 0 and writes a JSONL log to `notify.log`. Use `-LogOnly` to test the resolution without playing a sound, `-Force` to ignore mute, focus, and coalesce, and `-Toast` to show the toast. `-TestNotifications -DryRun` logs every supported provider and event pair without playing audio.

If Claude Watch is installed, `-StatusNotifications` reports the conflict. Fleet does not remove another extension's hooks. Disable Claude Watch in VS Code settings, or accept two sounds.

Use `-Lock` on Windows or `--lock` on macOS and Linux when creating a reusable job worktree.
Git applies the lock during creation. For an existing reusable worktree, run `git worktree lock <path>`.
Check the lock with `git worktree list --porcelain`. Use separate worktrees for tasks that need cleanup.

From 2.1.x, reinstall with `Install-AgentFleet.ps1` or the bootstrapper before using these commands. The new release uses update protocol 3, and a 2.1.x updater reports the protocol as incompatible instead of installing a partial runtime.

## How a Windows launch behaves

- **Environment.** Terminal panes, the clients in them and `-OpenTab` tabs start with your Windows sign-in environment, plus the `Env` of their job. Variables of the shell that ran `agent-fleet` do not reach them. For example, `NO_COLOR=1` from an agent or editor terminal does not turn off color in your clients. To give a variable to a client, put it in the job's `Env` or in your Windows user environment. `-Dispatch` and `-Queue` start no pane, so their clients run with the environment of the shell that calls them.
- **Window size.** Fleet moves or maximizes a window only after every pane in it has started. Windows Terminal 1.25 often stopped responding when its window changed size while it was still creating panes. The shared `SingleWindow` window then fills the monitor under the pointer. When a pane has not started after 20 seconds in a window that responds, the job still counts as open, Fleet leaves the window where Terminal opened it, and `agent-fleet -Arrange` places it later. A Terminal setting that opens every window maximized or full screen (`launchMode`) was not tested and can cause the same hang.
- **Pending launches.** Fleet records a pending launch before it opens a window, and a pending launch blocks its job until Fleet finds that window. At the next launch after a restart, Fleet moves a pending launch of an earlier boot to `state\retired`, because a restart closes every window. A pending launch of the current boot keeps blocking its job, and the message names the `-ResetPending` command. It also holds back an update, in the installation and in every profile, because they all run the same runtime. The `deferred` message names, for each one, the `-ResetPending` command that clears it and the file to delete if that command refuses for a reason other than an open window, or only the file when no command can clear it. A state or profiles folder that Fleet cannot list holds back the update in the same way, and the message names the folder. A launch that is not quiet shows the message as a warning. A check that waits is due again after an hour instead of a day, so the update follows soon after the pending launch is cleared, without a request to GitHub at every launch. `-UpdateStatus` then shows `deferred` with the time of that check. These update rules come with the `FleetUpdate.ps1` and `Start-Fleet.ps1` of 2.4.1. `-Update` and the daily update do not replace those two files, so an installation that updated itself gets these rules only when you install Agent Fleet again.
- **A frozen Terminal.** When Windows Terminal does not answer within 5 seconds, Fleet reports every job of that window as blocked instead of focusing or moving it. If it does not recover within a minute, end it. Closing a frozen window or ending `WindowsTerminal.exe` in Task Manager ends every Terminal window and its sessions, so save what you need from the other Terminal windows first.
- **Result.** `agent-fleet` exits with 0 when every selected job opened or was open, and with 1 when a job is blocked. Cancel in the launch selector exits with 0. A launch from the desktop or Startup shortcut shows a notice that lists the blocked jobs. The daily update check runs after either result, and with the `Start-Fleet.ps1` of 2.4.1 also after a launch that stops with an error. When another version was selected while the launch ran, by that check or by an update or rollback of another profile, the notice of the failed launch says to run `agent-fleet` again (with `-Profile` for a profile), not to roll back. When the check did not run because another update, rollback or installation was running, the notice says to run it again when that has finished.

### Known limits

- The `agent-fleet` command is a `.cmd` file, so `cmd.exe` reads its arguments first. A `%NAME%` in an argument expands, and a double quote or a line break inside a `-Prompt`, `-Message` or `-TabTitle` value can change or cut the value. Keep such text plain, or run `Start-Fleet.ps1` in the installation folder from PowerShell.
- Windows Terminal joins the client arguments of `-OpenTab` into one command line and expands `%NAME%` in it. An argument that ends with `\` or is empty can reach the client changed.
- A PowerShell window keeps the window code of Fleet (`FleetWindow.cs`) that it loaded first. If you run `Start-Fleet.ps1` yourself in a PowerShell window that stays open, such as a Fleet pane, and an update or a rollback selects a runtime of 2.4.1 or later whose window code has other methods, Fleet stops the launch and the job commands in that window, `-Status` and `-ResetPending` included, and asks for a new PowerShell. The update commands still work there. A runtime from before 2.4.1 does not check, so after a rollback to one, use a new PowerShell. A change inside a method that keeps its signature is used in its old form until then. The `agent-fleet` command and the shortcuts start a new PowerShell each time, so they work from the same window.
- Tiles are computed for the monitor under the pointer. On monitors with different scaling, a tile on the other monitor can come out larger after Windows rescales the window. Run `agent-fleet -Arrange` again from that monitor.

### Upgrading from 2.1.0

Version 2.1.0 could not open its window, so its daily update check never ran, and every launch left pending launches behind. Its updater also reads only Protocol 2 releases, and every release from 2.2.0 uses Protocol 3, so `agent-fleet -Update` on 2.1.x reports that the protocol is incompatible. Install again, with the bootstrapper or `Install-AgentFleet.ps1`. An installation keeps the `state` folders, and a pending launch of 2.1.0 has no boot record, so it still blocks its job and holds back later updates. Clear those pending launches after you install:

1. Close every Agent Fleet window and any window titled `Agent`.
2. For each job, run `agent-fleet -Job <id> -ResetPending`, and for each job of a profile, `agent-fleet -Job <id> -ResetPending -Profile <name>`. A blocked job names these commands. When a command refuses, or a profile has no manifest any more, delete its pending file, or the folder of the profile when you no longer use it.
3. Check that no `job-*.pending.json` file is left in the `state` folder of the installation (`%LOCALAPPDATA%\AgentFleet\state`) and in the `state` folder of each profile (`%LOCALAPPDATA%\AgentFleet\profiles\<name>\state`). `agent-fleet -Update` does not show them while the installed release is the newest one.

## Verification

- Windows: `pwsh -NoLogo -NoProfile -File tests/Test-Fleet.ps1`
- Windows: `pwsh -NoLogo -NoProfile -File tests/Test-Notify.ps1`
- Windows desktop with Windows Terminal: `pwsh -NoLogo -NoProfile -File tests/Test-NativeLaunch.ps1`. It opens and closes Terminal windows of a temporary installation and runs a small PowerShell probe in place of each client. GitHub Actions cannot run it, because its runners have no desktop session with Windows Terminal.
- macOS / Linux: `python3 -m unittest discover -s unix -p "test_*.py" -v`
