# sbx agent status (herdr plugin)

On Windows, herdr finds the agent in a pane from the pane's foreground process. When Claude Code runs inside a Docker Sandbox (`sbx run <sandbox>`), herdr sees only the shell and shows no agent or status for the pane.

This plugin fixes that. While the herdr server runs, it checks once a second for panes whose shell runs `sbx.exe run ...`. It reads each such pane's screen, classifies it with herdr's own Claude detection rules (`herdr agent explain`), and reports the state to herdr. The pane then shows in the sidebar as `claude-sbx` with the status `idle`, `working`, `blocked` or `unknown`. When the sandbox ends, the plugin releases the pane.

Every sandbox is assumed to run Claude Code.

## Requirements

- Windows.
- herdr 0.9.5 or later. herdr refuses to link the plugin on older versions.
- PowerShell 7 (`pwsh`) on `PATH`.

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

Start sandboxes with plain `sbx run <sandbox-name>`. A `claude-code.exe` hard link to `sbx.exe`, if you use one, is ignored by the plugin and can be deleted.

To try the script without restarting the server, run it by hand in any terminal. It stops when that terminal closes.

```powershell
pwsh -NoProfile -File .\sbx-agent.ps1
```

## The `claude-sbx` label

Sandbox panes appear as `claude-sbx`, not `claude`. herdr clears an unknown label like this by itself when the pane's shell returns to its prompt, so a stale row can't stay behind even if the plugin stops.

The label has side effects on config:

- **Sidebar.** `claude-sbx` rows use the shared `[ui.sidebar.agents] rows` layout, which is also what `claude` uses unless you override it. `[ui.sidebar.agents.rows_by_agent]` only accepts canonical agent ids such as `claude`, so the herdr docs don't support a `claude-sbx` entry there. If you have a `claude` override and want the same look for sandboxes, put that layout in `rows`.
- **Sound.** `[ui.sound.agents]` documents a fixed set of agent keys, and `claude-sbx` isn't one of them. Settings for `claude` don't apply to sandbox panes. Whether `claude-sbx = "on"` works is undocumented. If you try it, run `herdr server reload-config` and look for a config warning.

## Log

The plugin writes one line per tracked pane, state change, release and error to `sbx-agent.log` in its state directory (`HERDR_PLUGIN_STATE_DIR`). It clears the log at start and again whenever the file passes 1 MB. herdr shows a startup command's own output only after it exits, so use this log while the plugin runs.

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

Or use `herdr plugin disable local.sbx-agent` to keep it linked but stop it from starting. Any `claude-sbx` labels left over clear when their shells return to the prompt.

## Known herdr quirks this works around

- herdr 0.9.5 doesn't list `sbx.exe` as a pane's foreground process, so the plugin matches sandboxes to panes through the Windows process tree and each pane's `shell_pid`.
- `herdr agent explain --file` can crash on screens with trailing whitespace next to box-drawing characters. The plugin trims trailing whitespace before classifying, and retries a pane on the next check if classification still fails.
