# Agent Fleet

Run `agent-fleet` in PowerShell or CMD, or open the **Agent Fleet** desktop shortcut.
The shorter `fleet` command is an alias.

- `SingleWindow` (default) opens up to 4 tabs (max 4 panes per tab, 16 jobs total) in one Windows Terminal window.
- `JobWindows` opens one independent Terminal window per job.
- `Claude` opens `claude agents` and `Codex` opens `codex agents` by default; `OpenCode` supports multi-session CLI tabs; `Antigravity` (`agy`) runs one conversation per pane and scales across `Tab` groups or `-OpenTab`.
- Before a full launch in an interactive session, a small dialog asks which jobs to open and whether to start a headless `ollama serve`. "Do not ask again" saves the choice in `launch-preferences.json`. `agent-fleet -Select` shows the dialog again. Fleet never stops the `ollama serve` that it starts. The dialog needs the `Start-Fleet.ps1` of release 2.4.0 or later, and `-Update` does not replace that file: if no dialog appears after an update, install Agent Fleet again.
- `-Profile <name>` isolates `profiles/<name>/manifest.json`, state, and window identity per workspace.
- `-Status` names the configured client and adds `(live: ...)` when the open window still runs another client. Close the affected Fleet window(s), then relaunch to apply the manifest.
- `-Status [-Watch]`, `-NewWorktree`, `-OpenTab`, `-CleanWorktree`, `-Dispatch`, and `-Queue` manage sessions and worktrees safely.
- `-InstallNotifications` adds optional event-first sounds with a per-provider tone. The notifier lives in `%LOCALAPPDATA%\AgentFleet\notifications`; each Jobs pane receives `FLEET_CLIENT`, `FLEET_JOB_ID`, and `FLEET_NOTIFY`, and a named profile also receives `FLEET_PROFILE`. `-OpenTab` does not receive these variables; `-Dispatch` inherits the calling shell's environment.
- Maintainers: the notification tests use `-ConfigRoot` and `-IgnoreEnvironment`. `-ConfigRoot` is the base home; `CLAUDE_CONFIG_DIR`, `CODEX_HOME`, and `XDG_CONFIG_HOME` override it.
- Panes start with your Windows sign-in environment plus the `Env` of their job, not with the variables of the shell that ran Fleet.
- A pending launch that Fleet 2.1.1 or later recorded before a restart no longer blocks its job. A blocked job names the `-ResetPending` command when that command can clear it.
