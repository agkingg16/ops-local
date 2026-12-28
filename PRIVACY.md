# Privacy in Ops Local

Hardware monitoring works offline. Ops Local has no analytics service or
developer account. It does not upload hardware history. The optional AI
features below can contact external providers through software you install.

## Data on this Mac

While running, the app reads system counters about CPU, memory, storage,
network traffic volume, graphics, battery, temperatures and fans. It uses
process names and IDs in memory to show active processes. The history
database contains timestamps and numeric readings only. It excludes process
names, command lines, file contents, network destinations and message text.

The app stores its files under `~/Library/Application Support/Ops Local/`.

- `history.sqlite3` holds up to one numeric sample per minute. Starting in version
  0.2.0, readings remain until you explicitly clear history. Chart ranges
  limit what you see without deleting older samples.
- `widgets.json` saves menu bar selections. `menu-display.json` stores
  icon mode, unit choices and the network direction. Live memory pressure
  appears in the RAM meter and is not saved in the history database.
- `history-range.json` stores the last selected chart period.
- `questions.json` contains names, text and pin status for questions you explicitly
  save under Ask AI → Shortcuts. It excludes answers and automatically
  attached readings. Avoid saving secrets. Remove individual entries in
  Shortcuts. Clearing hardware history leaves your saved questions intact.
- `tools.json` contains absolute file paths for CLI tools you explicitly
  choose. This can include your Mac username. **Use automatic** removes
  the relevant selection. If settings are unreadable, **Reset CLI choices**
  replaces all selections with automatic discovery. CLI authentication
  is managed separately by the tools and never stored here.
- `claude-limits.json` holds the latest optional Claude Code quota snapshot.

These files use local user permissions without separate app-level encryption.
System backups may retain copies. macOS also manages preferences such as
window placement and the optional login item.

## Optional settings and local alerts

- `dashboard.json` stores the tile order, visibility, columns, network direction
  and AI section preference. Diagnostics uses live availability and write status.
- `alerts.json` stores enabled thresholds. Banners appear only while the app is
  running. No alert history or system notification permission is required.
- `quota-display.json` stores the pill, window and history settings. If enabled,
  `quota-history.json` stores hourly peaks for up to 720 clock hours, including
  the current hour. Records contain provider, limit duration, percentage and
  timestamps. Account switches share the profile. Turn history off and confirm
  to remove saved peaks. Clearing hardware history does not remove quota peaks.
- `updates.json` stores update preferences and check timing. Manual or opt-in
  daily checks contact GitHub for public release information. GitHub can see
  the network request. No profile, prompts or readings are sent. Downloads
  require your action in the browser. Installation is manual.

## Timeline, Git and automatic reports

- Timeline combines the selected profile’s hardware samples with optional
  local Git counts and saved weekly quota peaks. It keeps no separate log.
- Git starts with no folders selected. `git-projects.json` stores absolute
  paths, which can contain your username. Ops Local asks local Git for
  commit timestamps and counts them in memory. No commit subjects, authors,
  file diffs or repository credentials are stored. Opening Timeline or Git
  activity can read these folders. Reports only do so with Git totals enabled.
- `reports.json` holds your choices, period boundaries, time zone, numeric
  hardware summaries and optional aggregate commit and repository counts.
  It excludes folder names and account identifiers. Reports are off by
  default, stay on your Mac and are never emailed. Previews are temporary.
  Saved snapshots survive forgetting a repository and clearing hardware
  history. **Clear reports** removes reports and resets the schedule.

## Hardware reports

The app only writes a CSV when you choose **Save CSV** and a destination.
It contains the selected metrics, their units and summary values, sample
counts and the period boundaries in UTC. It excludes process names, profile
names, account details, prompts and paths. Exported files stay where you
save them, including in synced folders. Clearing history leaves those files
in place. Battery time estimates and power source are live readings only.

## Optional AI features

- **Check usage** starts the selected or detected Codex or Antigravity CLI.
  The CLI may contact OpenAI or Google using your existing sign-in. Ops Local
  requests usage limits. Readings stay in memory unless you opt into quota history. It does not send a
  chat prompt or consume reset credits during this check.
- **Claude Code status line** requires [manual setup](CLAUDE_CODE.md).
  Claude Code provides its status JSON on standard input. The helper saves
  only usage percentages, reset times and observation time. It makes no
  network request. A saved reading can outlast a change of account.
- **Ask AI** sends the previewed text only when you click Send. You can
  choose to include a CPU and RAM reading. The app passes the message on
  standard input to Codex or Claude Code in an empty temporary folder. It
  requests restricted, nonpersistent sessions and keeps no chat archive.
  The CLI can add context and contact its provider. Charges may apply.
- **Local model** sends the preview to a server you choose on 127.0.0.1.
  Ops Local sends one text message and its model ID. The server’s own logging,
  retention and forwarding settings apply. The app keeps the port, model and
  exchange in memory for the Ask window.
- **Copy for another AI** places the message on the system clipboard.
  Clipboard managers and synced devices may retain it. The app does not
  automatically send a copied message.

For a manually chosen Node script, trust both the selected CLI and
the native Node executable alongside it. Ops Local checks the launcher
header, ownership and permissions before using a sibling runtime. These
checks do not authenticate the vendor. Ops Local keeps the original script
path as a command argument, and the prompt stays on standard input.

Use trusted command-line tools. They run as your macOS user and manage their
own authentication, network access, policies and logs. Provider and
organization retention rules can apply even when Ops Local saves no chat.

## Clearing data

Use **Clear history** in the dashboard to delete hardware samples. Collection
continues while the app runs. To remove the app's local files, disconnect the
Claude Code status line if configured, disable the login item if enabled, quit
Ops Local and delete the folder above. This does not remove provider records,
clipboard contents or backups.
