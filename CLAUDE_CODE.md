# Show Claude Code limits in Ops Local

This integration is optional. Ops Local does not edit Claude Code settings.
Claude Code sends its [status line JSON](https://code.claude.com/docs/en/statusline)
to the local app executable. The helper reads five-hour, weekly and gateway
spend-limit percentages and their reset times. It saves those numbers and the
observation time in one private snapshot at
`~/Library/Application Support/Ops Local/claude-limits.json`.
It does not save the original input, account identifiers, prompts, project
paths or transcripts. The helper does not make network requests.

The helper and the app reader have separate controls. Claude Code can invoke
the helper while the dashboard is closed or Ops Local has quit. The helper
keeps writing until you change Claude Code’s status-line configuration.
Session activity has its own folder selection and never needs this helper.

## Setup

Put Ops Local in a stable location. Open **Status line…** under Claude Code or
**Claude Code setup…** in Ask AI and copy the setting for that installation and
profile. Merge it into the existing JSON object in `~/.claude/settings.json`.
Preserve existing settings. Read the next section first if you already use a
custom status line. This example uses the default profile in Applications.

```json
{
  "statusLine": {
    "type": "command",
    "command": "\"/Applications/Ops Local.app/Contents/MacOS/OpsLocal\" --claude-statusline"
  }
}
```

For a named profile, the command includes `--profile NAME` before
`--claude-statusline`. The capture writes `claude-limits.json` under that
profile and the default profile keeps its own snapshot. Copy a new setting if
you move the app or want Claude Code to send its status to a different profile.

Start a new Claude Code session. After your next ordinary response, the status
line should show any available quota percentages. In the 0.10.3 local preview,
right-click a meter, open **Automatic checks…** and enable **Claude** in the
same profile. This reads the snapshot immediately and at your chosen interval.
Open **AI usage** to inspect a reported window. The 0.8.0 download uses the
dashboard’s existing status-line display. A plain “Claude Code” line means the input did not
include a usable window. Some accounts do not expose these fields. Expired
limits cannot show a current balance. Preview readings also become stale
after 15 minutes without a new status-line observation. If you switch accounts, the last reading can remain until
your new account provides usage or the old window expires.

## Keep an existing status line

If your current command runs a script, you can keep its display by creating
a Bash wrapper that forwards the same standard input to both commands.
Replace the final script path below with your existing script. If you use a
named profile, add `--profile NAME` to the Ops Local command as above.

```bash
#!/bin/bash
tee >("/Applications/Ops Local.app/Contents/MacOS/OpsLocal" --claude-statusline >/dev/null) |
  "$HOME/.claude/my-existing-statusline.sh"
```

Save the wrapper as `~/.claude/ops-statusline.sh` and set the status line
command to `bash ~/.claude/ops-statusline.sh`. The wrapper does not write
the input to disk. Your existing script still has its usual access.

## Disconnect

Turn off **Claude** in **Automatic checks…** if available. Restore your
previous status line command or remove the optional `statusLine` property
in Claude Code. Restart Claude Code sessions that still use the old command.
Delete `claude-limits.json` from the matching profile to clear the snapshot.
If you enabled quota history, turn it off and confirm clearing saved peaks
to remove that profile’s stored peaks across all providers.
