# Connecting AI tools in the 0.10.3 local preview

Hardware monitoring, Home search and local session indexing require no AI
sign-in. Choose the source that answers your question. Some of these controls
are specific to the preview and may be absent from the 0.8.0 download.

## Check a usage limit once

From **Home**, choose **Connect AI tools…**. You can also open **AI usage**
and choose **Connections…**. Choose **Check usage** alongside the desired tool.

- **Codex** uses your signed-in Codex Mac app or CLI. If discovery fails,
  choose its app or the `codex` executable. Ops Local uses that selection for
  limit checks and Ask AI.
- **Gemini via Antigravity** requires a signed-in Google Antigravity tool
  supporting `agy usage --json`. Choose the `agy` executable if needed.
  Gemini in the browser and the standalone Gemini CLI have separate limits.

For an NVM installation, press **⇧⌘G** in the picker, enter
`~/.nvm/versions/node/` and choose the tool in the desired version’s `bin`
folder. Trust both the script and the Node runtime beside it.

These checks may contact OpenAI or Google. They send no chat question.
**Ask AI** has its own preview and Send button. Sending may incur charges.
The Claude Code CLI choice affects Ask AI independently of the status line.

## Keep readings current

Right-click a meter and choose **Automatic checks…**. Each switch starts a
check immediately. Choose 1, 5, 10, 15, 30 or 60 minutes per source. Approved checks
continue with the dashboard closed and resume when you open the same profile.
Turn the switch off to stop future checks. A command already started may
finish. Ops Local discards its late result.

### Review Codex and Antigravity approvals

**Upgrading from 0.10.2 or earlier?** Review automatic Codex and
Antigravity checks in each profile where you enabled them. Older approvals
lack the launch mode or file identity. A switch can stay on while checks
are paused.

1. Right-click a meter and choose **Automatic checks…**. In **Automatic
   limit checks**, look under Codex or Antigravity for **Approval required**.
2. Use **Choose tools…** to review the installation. For a Node launcher,
   check the Node runtime too. Leave checks off if either is unfamiliar.
3. Once you trust the installation, switch checks off and back on to
   approve it and run a check. Changing the interval alone keeps the old
   approval.

Ops Local compares the original and resolved paths, selection and launch
modes, and executable identity (device and inode) before each automatic
check and before accepting the result. For scripts using
`#!/usr/bin/env node`, this includes the Node runtime path and identity.
Replacing either executable at the same path can require approval again.
These checks cannot verify the publisher or detect every in-place edit.
Manual checks and **Ask AI** have separate controls.

### Other automatic checks

- **Claude** reads this profile’s [Claude Code status-line file](CLAUDE_CODE.md).
  Set up the helper first. The reader never opens a Claude conversation.
- **Duet** reads a weekly All models percentage from the open English
  **Settings → Usage** window in Claude Duet. This requires system-wide
  Accessibility access for Ops Local. Grant it only if you want this reader.
  Open the panel yourself. The reader does not open threads, click Refresh,
  read chat history or report a dollar balance. Missing, ambiguous or
  unrecognized text leaves the reading unavailable. An unchanged percentage
  expires after 15 minutes. Refresh the panel yourself if appropriate.
  The reader cannot prove freshness when the displayed number stays the same.

## If the pill shows no value

Open **AI usage** and check the selected limit. Duet supports Weekly only.
Limits expire at reset or after 15 minutes. A longer check interval can leave
an expected gap. Check the source’s last status, sign-in, permissions and
reported windows. A missing reading says nothing about remaining allowance.
**Pill settings…** controls presentation. Enabling a ring does not run a CLI.

## See token counts and estimated costs

Right-click a meter and open **Session activity…**. Select Claude Code,
Codex or Antigravity CLI and click **Choose folder…**.
The picker opens at the suggested folder when it exists and passes the
safety checks. If it opens elsewhere, press **⇧⌘G** to enter the path or
choose a trusted local folder you own. Confirm the folder, then turn on
**Collect while open** for each provider separately. Use **Read now** for
an extra scan.

| Source | Suggested folder |
| --- | --- |
| Claude Code | `~/.claude/projects` |
| Codex | `~/.codex/sessions` |
| Antigravity CLI | `~/.gemini/antigravity-cli/brain` |

Select a period and model. Enter your effective rates in USD per million input and output
tokens. Estimates cover priced events only. The app never converts quota
percentages into token counts. Pausing clears the in-memory index.
**Forget…** also removes the folder and rates. Source files remain intact.

### Standalone Gemini CLI sessions

Click **Gemini CLI…** in **Session activity** or right-click a meter and
choose **Gemini CLI sessions…**. Click **Choose folder…** and confirm
`~/.gemini/tmp`. If the picker opens elsewhere, use **⇧⌘G** to enter the path.
Turn on **Collect while open** separately. This reader works independently
of Antigravity quota checks.

## Read local model counts

In **Ask AI**, choose **Local model** and enter the port and model ID for a
trusted chat completions server on `127.0.0.1`. Review the message before
sending. Ops Local displays the response’s reported `usage.prompt_tokens`
and `usage.completion_tokens` when available. A total alone cannot supply
the split. Missing counts do not hide a valid answer.

For an in-memory running count, enable **Count tokens until I quit Ops Local**
before sending. It includes only new local replies with both counts, across
model choices in this running profile. The latest 4,096 reply observations
are retained. Turn the switch off or quit to clear them. The server may
have separate logging, forwarding and retention policies.

Ask AI has no connection to the manual conversation archive. To keep a
specific excerpt, open **Conversation archive…** from the meter’s right-click
menu, select **Add text**, title and paste the excerpt, then confirm that
save. Saved excerpts are unencrypted. Never include credentials.
