# Privacy in Ops Local

Hardware monitoring works offline. Ops Local has no analytics service or
developer account. It does not upload hardware history. The optional AI
features below can contact external providers through software you install.

## Data on this Mac

While running, the app reads system counters about CPU, memory, storage,
network traffic volume, graphics, battery, temperatures and fans. It uses
process names and IDs in memory to show active processes. The history
database holds numeric readings, timing and retention settings. It excludes process
names, command lines, file contents, network destinations and message text.

The app stores its files under `~/Library/Application Support/Ops Local/`.

- `history.sqlite3` holds up to one numeric sample per minute. By default
  history stays until you clear it. The dashboard’s **Hardware history**
  menu offers 30, 90 or 365 days of retention. With expiry enabled, the
  database uses clock and uptime values to check for unexpected time changes.
  Each successful fresh sample can delete up to 1,440 expired rows. Cleanup
  can lag after downtime or a clock change. Chart ranges only change what
  you see. Clearing history preserves the retention setting and leaves saved
  reports and exports in place.
- `widgets.json` saves menu bar selections. `menu-display.json` stores
  icon mode, unit choices and the network direction. Live memory pressure
  appears in the RAM meter and is not saved in the history database.
- `history-range.json` stores the last selected chart period.
- `questions.json` contains names, text and pin status for questions you explicitly
  save under Ask AI → Shortcuts. It excludes answers and automatically
  attached readings. Avoid saving secrets. Remove individual entries in
  Shortcuts. Clearing hardware history leaves your saved questions intact.
- `archive.json`, when present, holds manually saved clippings in plain text.
  **Conversation archive… → Add text** requires consent for each save.
  Search and delete individual items within the archive. Neither Ask AI nor
  Home search indexes these texts. Each entry includes a title, full pasted
  text, a generated ID and a saved date. The local format allows up to
  100 entries, 128 KiB of text each and 4 MiB total. Treat the whole file as sensitive. It has no
  automatic expiry. Quitting the profile and deleting this file removes
  all of its clippings. Clearing hardware history has no effect on it.
- `tools.json` contains absolute file paths for CLI tools you explicitly
  choose. This can include your Mac username. **Use automatic** removes
  the relevant selection. If settings are unreadable, **Reset CLI choices**
  replaces all selections with automatic discovery. CLI authentication
  is managed separately by the tools and never stored here.
- `claude-limits.json` holds the latest optional Claude Code quota snapshot.

These files use local user permissions without separate app-level encryption.
System backups may retain copies. macOS also manages preferences such as
window placement and the optional login item.

## Home and local activity readers

The following controls describe the 0.10.3 local preview. Closing a window
leaves enabled readers running. Quit each profile separately to stop its
readers. A named profile has its own files under `Profiles/<name>/` inside
the support folder. Profiles share the current macOS user’s permissions,
installed tools and provider logins. Opening several profiles can repeat
checks against the same account. When you open a profile from the picker,
the new copy checks the device and inode of both the support folder and
the selected profile against the picker’s selection. If a folder disappears
or its identity changes during launch, that copy stops before loading
settings or starting collectors.

Home combines current limits, session summaries, local Git counts, mean CPU,
sampled app time and workflow counts. **Local questions** recognizes a
fixed set of phrases and reads only visible widget summaries. Other searches
filter those widgets. Search text stays in the view and is never saved as
a question or sent to an AI provider. A period change can recount selected
Git folders. Hiding a widget leaves its source permissions and saved data
in place.

| File in this profile | Saved locally | Stop or remove |
| --- | --- | --- |
| `collection.json` | Limit check switches and intervals. Codex and Antigravity approvals include the original and resolved CLI paths, selection and launch modes, device and inode. Node launchers also store the runtime paths, device and inode. | Turn off each source in **Automatic checks…**. Disabling a CLI check clears its approval there. **Use automatic** separately forgets the explicit selection in `tools.json`. |
| `usage-claude.json`, `usage-codex.json`, `usage-antigravity.json` | Absolute session folder path, device and inode, enabled state, interval and model names with any manually entered rates | Pause to clear in-memory results. **Forget…** also removes the folder selection and rates. |
| `gemini-sessions.json` | Gemini CLI folder path, device and inode, and collection switch | Turn off **Collect while open** to clear in-memory results. **Forget folder** removes the selection. |
| `app-activity.json` | Selected bundle IDs, sampling choices and estimated seconds per hour | **Pause** retains totals. Remove an app to clear its rows or **Reset activity…** to clear all selected apps and totals. |
| `workflow-results.json` | Folder path, device and inode, enabled state and cadence | **Pause** clears the view. **Clear** removes the selection and schedule. The source files stay in place. |

Automatic Codex and Antigravity checks compare the installed tool with the
saved approval before a check and before accepting its result. A mismatch
or an older approval missing the launch mode or file identity requires you to review the
installation and switch checks off and on again. Paths can reveal your
username. File identity checks cannot detect every in-place edit or verify
the publisher. Manual checks and **Ask AI** have separate controls.

Session scans read JSONL bytes, which can include sensitive chat content.
The Antigravity CLI reader includes the hidden `.system_generated/logs`
directory in UUID session folders. It reads only `transcript.jsonl` and
`transcript_full.jsonl` there. A changed folder identity requires a new
selection. The decoder extracts metadata fields only. In memory the index can include
timestamps, model labels, final working-folder names, hashed identifiers and
token counts from the past 30 days. Model and project labels can reveal
private information. Session scans never upload these files or persist a
transcript index. Leaving files in a selected folder makes them eligible for
a later scan. Forgetting a source does not delete original transcripts.

The separate **Gemini CLI sessions…** reader opens `session-*.json` and
`session-*.jsonl` in each project’s `chats` folder under the selected
directory. These files can contain private messages. The reader uses
session and message identifiers to combine updates and holds timestamps,
model labels and token counts in memory for summaries covering up to 30 days.
It makes no provider requests and leaves the original files in place.

App activity checks the foreground application and a scalar idle duration.
Only selected bundle IDs contribute. It stores neither input events nor
window titles. It prunes hourly rows older than 30 days when loading,
configuring or sampling. While paused or quit, files may remain until the
next pruning pass. If the clock moves back, future hourly totals remain
stored and stay out of summaries until their hour arrives. Samples can
miss short visits and idle transitions.

Workflow checks inspect one folder’s immediate entries for
`*.ops-result.json` files. Run IDs, result categories, outcomes and finish
times appear in memory. A scan expires after one check interval. No commands
are executed. Use opaque run IDs and keep logs and secrets out of filenames
and result objects. The originating tools control source-file retention.

## Optional settings and local alerts

- `dashboard.json` stores Home and Mac order, visibility, column choices,
  network direction and AI section visibility. **Export current…** in
  **Dashboard layouts…** saves these choices in JSON at the location you
  select. Version 1 contains only the dashboard layout. **Include pill
  appearance in export** creates a version 2 file with mode, theme, opacity,
  the Used or Left choice and provider colors. Color choices can reveal provider names.
  **Apply pill appearance** is separate from **Apply layout** and leaves
  pill visibility, position, provider order, limit windows and warnings alone.
  Both formats exclude profile names, paths, activity, accounts and collector
  settings. An imported layout can show previously hidden summaries, including
  Git counts from already selected folders. It cannot select new sources.
  Delete exports separately, including copies in synced folders.
- **Diagnostics → Check files** checks local tool availability without
  starting a provider check.
- `alerts.json` stores enabled thresholds. Banners appear only while the app is
  running. No alert history or system notification permission is required.
- `quota-display.json` stores pill settings, the default limit, per-provider
  window choices and history preferences. If enabled,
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
  local Git counts, saved weekly quota peaks, estimated time across selected
  apps and workflow outcomes. App and workflow summaries refresh when those
  sources change. **AI sessions** summarizes enabled Claude Code, Codex,
  Antigravity CLI and Gemini CLI scans for the selected range within the
  last 30 days. The summary uses existing in-memory indexes even when
  collapsed. It updates when session sources change. Interval filters
  affect the rows only. Timeline keeps no separate session index or log.
- Git starts with no folders selected. `git-projects.json` stores absolute
  paths, which can contain your username, and the device and inode of each
  selected repository root and its `.git` directory. Older path-only entries
  and changed directory identities require confirmation in **Git activity**
  before Git can read commits there. Ops Local checks both directories
  before running Git, keeps them open during the read and rechecks their
  identities before accepting the results. **Refresh** retries a read with
  the saved selection. Only **Choose again…** or a new selection authorizes
  a replacement folder. Ops Local counts commit timestamps in memory. It
  stores no commit subjects, authors, file diffs or repository credentials.
  Opening Timeline, Git activity or Home with its Git widget visible can
  read these folders. Reports only do so with Git totals enabled.
- `reports.json` holds your choices, period boundaries, time zone, numeric
  hardware summaries and optional aggregate commit and repository counts.
  It excludes folder names and account identifiers. Reports are off by
  default, stay on your Mac and are never emailed. Previews are temporary.
  Automatic saving skips periods with neither hardware samples nor confirmed
  commits. The app remembers empty periods in memory to avoid repeated
  reads. When a schedule reaches its storage limit, only a newer period
  can replace a saved report. A clock or time zone change can pause saving
  for that schedule without deleting existing snapshots.
  App time, workflow results and AI sessions in **Open in Timeline** come
  from the current sources and are excluded from the saved report. Hardware
  comparisons use adjacent saved snapshots. Unsaved previews read both periods from
  local hardware history. Neither comparison reads a second period of Git data.
  Saved snapshots survive forgetting a repository and clearing hardware
  history. **Clear reports** removes reports and resets the schedule.

## Hardware history files

**Transfer hardware history…** exports unencrypted JSON Lines with the
selected time bounds, sample timestamps, numeric hardware readings, a
summary and a checksum. The file can reveal usage patterns and hardware
characteristics. It excludes profile names, process names, AI activity,
Git data and settings. The checksum helps detect damage. It cannot
authenticate the file’s creator.

Previewing reads the file without adding samples. Check the filename and
destination profile before choosing **Import missing minutes**. Ops Local
checks the file again and skips samples outside the destination’s current
retention period. A changed file or a history clear after preview invalidates
the import. Clearing history during staging also prevents the older import
from putting samples back. Existing minutes are preserved. Imported readings
mix with local samples in charts and future reports. There is no per-import undo. Clearing
history or shortening retention leaves exported files and synced copies
in place. Delete those separately.

## Hardware reports

The app only writes a CSV when you choose **Save CSV** and a destination.
It contains the selected metrics, their units and summary values, sample
counts and the period boundaries in UTC. It excludes process names, profile
names, account details, prompts and paths. Exported files stay where you
save them, including in synced folders. Clearing history leaves those files
in place. Battery time estimates and power source are live readings only.

## Optional AI features

- **Check usage** and enabled automatic checks start the selected or detected Codex or Antigravity CLI.
  The CLI may contact OpenAI or Google using your existing sign-in. Ops Local
  requests usage limits. Readings stay in memory unless you opt into quota history. It does not send a
  chat prompt or consume reset credits during this check.
- **Claude Duet** is a separate opt-in. It requires system-wide Accessibility
  permission, which can give the app broader access than this feature uses.
  The reader examines accessibility attributes of the open English Usage
  panel for the weekly percentage. It does not scan threads, navigate the
  app or save the panel text. Quota history can retain the percentage.
  Turn off **Duet** in **Automatic checks…** and revoke Ops Local in macOS
  **Privacy & Security → Accessibility** if you no longer want this access.
- **Claude Code status line** requires [manual setup](CLAUDE_CODE.md).
  Claude Code provides its status JSON on standard input. The helper saves
  only usage percentages, reset times and observation time. It makes no
  network request. Claude Code can run it even when Ops Local is closed
  or automatic reading is off. A saved reading can outlast a change of account.
- **Ask AI** sends the previewed text only when you click Send. You can
  choose to include a CPU and RAM reading. The app passes the message on
  standard input to Codex or Claude Code in an empty temporary folder. It
  requests restricted, nonpersistent sessions. Ask AI does not automatically
  save exchanges to the manual archive.
  The CLI can add context and contact its provider. Charges may apply.
- **Local model** sends the preview to a server you choose on 127.0.0.1.
  Ops Local sends one text message and its model ID. The server’s own logging,
  retention and forwarding settings apply. The app keeps the port, model and
  exchange in memory for the Ask window. The response may contain token
  counts, which the app can display without another request. If you enable
  **Count tokens until I quit Ops Local**, the app keeps the last 4,096
  local reply observations in memory in this running profile. The counter
  records timestamps and available token counts only. It excludes model IDs,
  prompts and answers. Only complete input and output pairs add to totals.
  Home can display these counts in AI sessions for the selected period.
  **Show local model activity** in Pill settings saves a visibility preference
  in `quota-display.json`. It can expose this run’s token totals and reply
  coverage on screen, including while the dashboard is closed. Showing the
  indicator never starts counting or contacts a server. Hiding it leaves
  counting unchanged. Local counts stay out of quota history.
  Counting starts off on each launch. Turning it off clears observations.
  Quitting also clears them. These actions do not change the server’s logs.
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

## If a stop or removal fails

If the profile cannot save an opt-out, the affected check stops for this
session. A failed **Forget** in Git activity pauses all Git reads in this
profile. A failed report settings change pauses reports. **Previous settings
or data may return at the next launch.** Check free space and profile write
access. Retry before quitting and make sure the warning clears.

| Where the warning appears | Retry control |
| --- | --- |
| Automatic checks, Session activity, Gemini CLI sessions or Software updates | **Retry saving off** |
| App activity or Workflow results | **Retry saving paused settings** |
| Git activity | **Retry saving removal** |
| Reports | **Retry saving** |
| Quota history | **Retry clearing saved peaks** |

On normal quit, Ops Local retries pending stops and removals. If any
remain unsaved, a warning names the profile and sources. Choose **Keep open**
to fix the problem and retry. **Quit anyway** accepts the risk that previous
settings will resume. A forced quit can skip both the retry and warning.
Turning off a check cannot recall a request already delivered to a provider.

## Clearing data

Use **Clear history** in the dashboard to delete hardware samples. Collection
continues while the app runs. Quota peaks, app activity, saved prompts and
reports have separate controls. Turning off quota history stops new recording
immediately. If existing peaks remain, use **Retry clearing saved peaks**.

To remove one named profile, disconnect any Claude Code status line pointing
to it, quit that copy and remove only its folder under `Profiles/`. To remove
all profiles, first disconnect the helper and turn off **Open at Login**.
Quit every copy and remove `~/Library/Application Support/Ops Local/`.
That folder includes the default profile and all named profiles. Each named
profile saves Quick Start completion in its own `onboarding.json`. The default
profile saves this flag in macOS preferences (`setupGuideCompleted`), so it
can survive folder removal. To reopen the guide, choose **Quick start** from
the dashboard’s ellipsis menu.

Remove the app bundle and revoke any Accessibility permission separately. Original
transcripts, Git folders, workflow results, exported layouts, history files,
exported reports, provider records, clipboard contents and backups are
outside these controls.
