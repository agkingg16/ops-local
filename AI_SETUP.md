# Connecting AI tools in the 0.10.1 local preview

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
check immediately. Choose 1, 5, 10, 15, 30 or 60 minutes per source. Checks
continue with the dashboard closed and resume when you open the same profile.
Turn the switch off to stop future checks. A command already started may
finish. Ops Local discards its late result.

- **Codex and Antigravity** use the approved installation. If the path
  changes or disappears, check the selection in Connections. Turn automatic
  checks off and back on only after reviewing the replacement.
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

Open **Session activity…** separately and choose a trusted local Claude Code
or Codex session folder. Enable **Collect while open**, then select a period
and model. Enter your effective rates in USD per million input and output
tokens. Estimates cover priced events only. The app never converts quota
percentages into token counts. Pausing clears the in-memory index.
**Forget…** also removes the folder and rates. Source files remain intact.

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
