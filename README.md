# sbx agent status (herdr plugin)

On Windows, herdr finds the agent in a pane from the pane's foreground process. When an agent such as Claude Code or Codex runs inside a Docker Sandbox (`sbx run ...`), herdr sees only the shell and shows no agent or status for the pane.

This plugin fixes that. While the herdr server runs, it checks once a second for panes whose shell runs `sbx.exe run ...`. For each such pane it works out which agent the sandbox runs, reads the pane's screen, classifies it with herdr's own detection rules for that agent (`herdr agent explain --agent <agent>`), and reports the state to herdr. The pane then shows in the sidebar as `<agent>-sbx`, for example `claude-sbx` or `codex-sbx`, with the status `idle`, `working`, `blocked` or `unknown`. When the sandbox ends, the plugin releases the pane.

## Which agent a sandbox runs

The plugin reads the agent from the `sbx run` command line when it names a built-in agent (`sbx run codex`, `sbx run claude --name x`). Arguments after `--` are ignored.

When the command line only names a sandbox (`sbx run --name doc-store` or `sbx run doc-store`), the plugin runs `sbx ls --json` once and takes that sandbox's agent from it. It runs the same `sbx.exe` the sandbox was started with, with a 5 second timeout. A failed or slow `sbx ls` is logged.

The agent is worked out once, when the plugin starts tracking the pane, and doesn't change while that sandbox runs.

## Labels and the `unknown` status

- **Agents herdr has detection rules for** (on herdr 0.9.5: `claude`, `codex`, `copilot`, `cursor`, `devin`, `droid`, `kiro`, `opencode`) show as `<agent>-sbx` with the status herdr's rules give for the screen. herdr decides which agents have rules; the plugin keeps no list of them.
- **Agents herdr has no rules for**, such as `shell` or `docker-agent`, show as `<agent>-sbx` (`shell-sbx`) with the status `unknown`, and stay `unknown` until the sandbox ends.
- **Sandboxes whose agent can't be worked out** show as `sbx` with the status `unknown`. This happens for a sandbox kit given as a path or OCI reference (`sbx run ./my-kit`), a name that `sbx ls` doesn't list, or a failed `sbx ls`. The plugin never guesses an agent for them.

## Requirements

- Windows.
- herdr 0.9.5 or later. herdr refuses to link the plugin on older versions.
- PowerShell 7 (`pwsh`) on `PATH`.
- The Docker Sandboxes `sbx` CLI. The plugin calls `sbx ls --json` only for sandboxes started by name (see above).

## Install

1. Link the plugin from this folder:

   ```powershell
   herdr plugin link C:\path\to\herdr-agent-plugin
   ```

2. Restart the herdr server. Startup plugins don't run on `link` or `enable`, only when a server starts. Stopping the server ends every program running in a herdr pane, so save your work first.

   ```powershell
   herdr server stop
   herdr
   ```

3. Check that the plugin is enabled:

   ```powershell
   herdr plugin list --json
   ```

Start sandboxes with plain `sbx run <agent>` or `sbx run <sandbox-name>`. A `claude-code.exe` hard link to `sbx.exe`, if you use one, is ignored by the plugin and can be deleted.

To try the script without restarting the server, run it by hand in any terminal. It stops when that terminal closes.

```powershell
pwsh -NoProfile -File .\sbx-agent.ps1
```

## The `<agent>-sbx` labels and config

Sandbox panes appear as `<agent>-sbx` (for example `claude-sbx`), not as the agent's own id (`claude`). herdr clears an unknown label like this by itself when the pane's shell returns to its prompt, so a stale row can't stay behind even if the plugin stops.

The labels have side effects on config. The examples use `claude-sbx`; every `<agent>-sbx` and `sbx` label behaves the same way:

- **Sidebar.** `claude-sbx` rows use the shared `[ui.sidebar.agents] rows` layout, which is also what `claude` uses unless you override it. `[ui.sidebar.agents.rows_by_agent]` only accepts canonical agent ids such as `claude`, so the herdr docs don't support a `claude-sbx` entry there. If you have a `claude` override and want the same look for sandboxes, put that layout in `rows`.
- **Sound.** `[ui.sound.agents]` documents a fixed set of agent keys, and `claude-sbx` isn't one of them. Settings for `claude` don't apply to sandbox panes. Whether `claude-sbx = "on"` works is undocumented. If you try it, run `herdr server reload-config` and look for a config warning.

## Log

The plugin writes one line per tracked pane (with its label), `sbx ls` call, state change, release and error to `sbx-agent.log` in its state directory (`HERDR_PLUGIN_STATE_DIR`). It clears the log at start and again whenever the file passes 1 MB. herdr shows a startup command's own output only after it exits, so use this log while the plugin runs.

When run by hand, the state directory is `.state` next to the script.

## Tests

The tests need Pester 5 or later:

```powershell
Install-Module Pester -Scope CurrentUser -MinimumVersion 5.0
Invoke-Pester -Path .\tests -Output Detailed
```

Most tests mock herdr. A few call the real `herdr` on `PATH` (`--version` and one `agent explain` on a captured screen) and are skipped when it isn't installed. The fixtures in `tests/fixtures` were captured from real sandbox panes.

## Remove

```powershell
herdr plugin unlink local.sbx-agent
herdr server stop
herdr
```

Or use `herdr plugin disable local.sbx-agent` to keep it linked but stop it from starting. Any `<agent>-sbx` or `sbx` labels left over clear when their shells return to the prompt.

## Known herdr quirks this works around

- herdr 0.9.5 doesn't list `sbx.exe` as a pane's foreground process, so the plugin matches sandboxes to panes through the Windows process tree and each pane's `shell_pid`.
- `herdr agent explain --file` can crash on screens with trailing whitespace next to box-drawing characters. The plugin trims trailing whitespace before classifying, and retries a pane on the next check if classification still fails.
