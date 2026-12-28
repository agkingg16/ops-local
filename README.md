# Ops Local

Watch CPU, memory, storage, graphics, network and battery from your Mac’s menu bar. Choose the meters you want and inspect their history locally. Hardware monitoring works offline without a login.

**[Download Ops Local for Mac](https://github.com/agkingg16/ops-local/releases/download/v0.8.0/Ops-Local-0.8.0-arm64.zip)** · Apple silicon · macOS 14 or newer · [MIT](LICENSE)

**0.10.3 local preview** · The download above is 0.8.0. [Build this checkout](#build-on-your-mac)
to try Home, customizable quota gauges, opt-in background checks, app
activity, workflow results and Timeline. This preview adds
[Gemini CLI sessions](#read-gemini-cli-sessions),
[hardware history transfer](#transfer-hardware-history) and
[report comparisons](#save-automatic-reports).

## Install the Mac app

1. Download **Ops-Local-0.8.0-arm64.zip** above, or find it in [Releases](https://github.com/agkingg16/ops-local/releases).
2. Unzip it. Quit any earlier copy and move **Ops Local.app** into **Applications** before opening it. For a user-only installation, use `~/Applications`.
3. Open the app and choose your meters in **Quick Start**. Click a meter in the menu bar to return to the dashboard. There is no permanent Dock icon.

No Xcode or terminal commands are needed for the packaged app. If you move the app after configuring the Claude Code status line, copy the setting again from the new location. See [Privacy and removal](PRIVACY.md).

## Choose your setup

- **Hardware only** works offline. Choose the meters you want in Quick Start.
- **Hardware and AI usage** adds checks for your own installed tools. [Connection guide](AI_SETUP.md)
- **Separate setups** use [named profiles](#profiles) to keep preferences and history apart.

## Build on your Mac

Use Apple silicon and macOS 14 or later with a current Xcode macOS SDK selected. Extract the source ZIP, open Terminal in this folder, and run:

```sh
./scripts/install-local.sh
```

The installer builds and verifies a local copy of **Ops Local.app** in
`~/Applications`, then opens it. Use `--no-open` to install without launching.
Reinstalling the same verified version leaves it in place. To upgrade, quit
Ops Local and run `./scripts/install-local.sh --upgrade` from the newer source
folder. The installer builds and verifies the new copy before replacing the
old app. It prints the location of the previous app bundle for rollback.
Preferences and history live in Application Support and the installer leaves
them in place. To roll back, quit Ops Local, move the newer app aside and
move the retained app back to `~/Applications/Ops Local.app`.
If you replace a Developer ID app with a local build, the local copy loses
the ability to check updates against the original signing team.
Hardware monitoring needs no Homebrew, Python, Node or Postgres setup. The app
and sensor helper are self-contained and local builds are ad-hoc signed. Sign in
to optional AI tools separately before connecting them in Ops Local.

To keep a ZIP for the Mac where you built it, run `./scripts/package.sh` and
open `dist`. The source tests are available separately as `./scripts/test.sh`.

## What to try in the 0.10.3 local preview

The following sections describe this checkout. Some controls will be missing
if you installed the [0.8.0 download](#install-the-mac-app). Build the preview
on your Mac to try them. All the optional readers below run inside Ops Local.
Closing the dashboard leaves them running. Quitting that profile stops its
checks. The Claude Code status line is a separate command that Claude Code
can still invoke.

### Start with Home

Right-click a meter, choose **Open dashboard**, then select **Home** beside
**This Mac**. While the dashboard is open, press **⌘1** for Home or **⌘2**
for This Mac. The ellipsis menu on either tab includes **Quick start** and
**Privacy guide**. Use **Widgets** to show or hide AI sessions, Limits now, Git
activity, This Mac, App activity and Workflow results. Keep at least one.
**Show all** restores visibility. Click a summary to open its details.
Right-click a widget to hide it or move it to the first position.
Right-click **AI sessions** for **Session folders…** and **Gemini CLI…**.
Hiding a widget leaves its source settings alone.

**Today** starts at local midnight. **This week** starts on Monday at local
midnight. **Limits now** always shows current readings.

Choose **Local questions** in the empty search field, or press **⌘K** and
type `How many commits this week?`, `Average CPU today` or
`How much quota is left?`. The menu follows your visible widgets and covers session
tokens, time in selected apps and workflow results. Answers appear as you
type. Git counts include all authors. Session and quota figures are shown
by source so you can see gaps in coverage.

The words `today` and `week` change the period. Other searches filter visible
summaries by keyword. Press Return to open a single result or Escape to
clear the query and keep the period. Questions stay on this Mac and use
local summaries. **Ask AI** is a separate action.

Refresh the overview with **⌘R**. It refreshes about once a minute while
active. Home uses available readings and can recount selected Git folders.
Refreshing Home does not force a provider check or a transcript scan.
Use **Widgets → Move to first position** to put a summary at the top.
**Single column** gives each widget the full width. **Restore Home layout**
resets only the arrangement and visibility of Home widgets.

### Choose what runs in the background

Right-click a menu bar meter to open these controls. Start with one source.
Look at its last check and any warnings before interpreting the totals.

| Control | First action | While the profile runs |
| --- | --- | --- |
| Automatic checks… | Enable individual providers | Immediately, then every 1, 5, 10, 15, 30 or 60 minutes |
| Session activity… | Select a provider and folder, then turn on **Collect while open** | Immediately, then every 5, 15 or 60 minutes |
| Gemini CLI sessions… | Choose the local Gemini CLI folder, then turn on **Collect while open** | Immediately, then every 15 minutes |
| App activity… | Choose local apps, then **Start sampling** | Every 5, 15 or 30 seconds |
| Workflow results… | Choose a folder and confirm **Enable checks** | Immediately, then every 1, 5, 15, 30 or 60 minutes |
| Reports… | Enable daily or weekly snapshots | Checks for completed periods about every five minutes |

These settings are independent. A slower cadence can leave gaps. Sleeping
or quitting the Mac can also leave gaps. To start the default profile at
login, choose **Open at Login** in the meter’s right-click menu.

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

If you see a warning after turning a source off, the previous setting can
return on relaunch. Check free space and write access to the profile, then
use the [retry control for that source](PRIVACY.md#if-a-stop-or-removal-fails)
before quitting. A normal quit retries pending stops. If **Some privacy
changes couldn’t be saved** appears, choose **Keep open** to retry.
If you choose **Quit anyway**, earlier settings may resume on launch.

### Inspect session totals and estimated costs

In **Session activity**, select a provider and click **Choose folder…**.
The picker opens at the suggested folder when it exists and passes the
safety checks. If it opens elsewhere, press **⇧⌘G** to enter the path or
choose a trusted local folder you own. Confirm the folder, then turn on
**Collect while open** for each provider separately. Use **Read now** for
an extra scan.

| Provider | Suggested folder | What counts |
| --- | --- | --- |
| Claude Code | `~/.claude/projects` | Distinct assistant message IDs. Input includes reported cache reads and writes. |
| Codex | `~/.codex/sessions` | Last response at each distinct cumulative checkpoint. |
| Antigravity CLI | `~/.gemini/antigravity-cli/brain` | Completed model planner responses by session and step index. Cache and reasoning counts aren’t added separately. Project labels are unavailable. |

The Antigravity reader looks for `transcript.jsonl` and `transcript_full.jsonl`
under each UUID session’s `.system_generated/logs` directory. This local
reader works independently of Antigravity quota checks. If you replace a
session folder or upgrade from settings without a saved folder identity,
choose the folder again and re-enable collection.

Group by model or project, filter labels, and select 24 hours, 7 days or
30 days. Treat totals as provisional when Home shows **Partial**. A scan
may still be running, or its results may be stale or incomplete. Check the
last read time and the incomplete and priced event counts in **Session
activity**. Conflicting duplicates contribute no tokens or cost.

- Counts require both input and output. Missing model or project names
  appear as unknown. Working folders with equal final names are grouped.
  Sessions and tokens cannot establish who authored a commit.
- Choose **Set rate** beside a model and enter effective input and output
  rates in USD per million tokens. Use **Edit rate** to change or clear them.
  The estimate applies the current rates to all visible dates.

The scanner uses recognized local JSONL files from the last 30 days. Each
pass is bounded to 24,000 directory entries, 4,096 candidate files, 128 MiB
of new reads and 100,000 events, with a ten-second budget. Records over 2 MiB,
incomplete final lines, unsupported formats and skipped files can leave totals
partial. Raw logs may contain private messages. See [Privacy](PRIVACY.md)
before enabling this reader.

### Read Gemini CLI sessions

Click **Gemini CLI…** in **Session activity** or right-click a meter and
choose **Gemini CLI sessions…**. Click **Choose folder…** and confirm
`~/.gemini/tmp`. If the picker opens elsewhere, use **⇧⌘G** to enter the path.
Turn on **Collect while open**. This reader runs independently of Antigravity
and requires no provider sign-in. Choose **Read now** for an extra scan.

Review responses by model for 24 hours, 7 days or 30 days. The reader groups
repeated updates by session and message ID. Totals use reported tokens only
when input, output and total counts are consistent. Cached input counts
once. Check the missing counts and skipped records before using a total.

Scans look under each project’s `chats` folder for `session-*.json` and
`session-*.jsonl`. Files over 8 MiB are skipped. Each pass has an eight-second
budget and limits of 64 MiB, 1,024 files, 16,384 directory entries and
20,000 distinct responses. Large collections can yield an incomplete or
unavailable result. Turn off collection to clear in-memory results.
**Forget folder** also removes the saved selection.

### Save a conversation excerpt

Right-click a meter and open **Conversation archive…**. Choose **Add text**,
enter a title and paste the text you want to retain. Review the excerpt for
sensitive content. Check the consent box and click **Save clipping** for each
entry. If you close the archive or quit with an unsaved draft, you can cancel
to keep editing. Search titles and text inside the archive. To remove one entry,
select it, choose **Delete clipping…** and confirm. This is a manual library. Ask AI neither saves replies into it nor uses it as context.

Each profile can hold up to 100 entries. Titles allow up to 100 characters.
Each excerpt can use up to 128 KiB of UTF-8 text, subject to a 4 MiB limit
for the encoded archive. Entries remain in the unencrypted `archive.json`
file until removed. See [Privacy](PRIVACY.md) for full removal instructions.

### Estimate foreground app time

In **App activity**, choose up to 32 applications. All copies sharing a
selected bundle ID count. Only consecutive active samples of the same app
contribute to the estimate. App switches, sleep, lock, gaps, and periods
that may include 60 seconds of inactivity can leave time uncounted. Short
visits can be missed. Select Today, 7 days or 30 days to compare sampled time.
Use **Pause** to stop sampling and keep totals. Remove an app to clear its
rows, or choose **Reset activity…** to stop and clear the whole selection.
If the clock moves behind the latest saved hour, sampling pauses until
that hour arrives again. Check your Mac’s date and time before resetting.

### Read workflow results

Choose one dedicated local folder in **Workflow results**. The picker’s
**Enable checks** button starts reading it. Your own build or test process
must supply the files. Ops Local never executes a workflow. Write each result
to a temporary file, then rename it to a visible name ending in
`.ops-result.json` directly inside that folder. For example, a file named
`build-42.ops-result.json` could contain this single UTF-8 object.

```json
{"run":"build-42","kind":"build","outcome":"passed","finished_at":1767225600}
```

Use the actual finish time in whole positive Unix seconds. A historical
example won't appear in Home's current period. Supply exactly four keys.

| Key | Accepted value |
| --- | --- |
| `run` | Unique ID of 1–48 ASCII letters, digits, underscores or hyphens |
| `kind` | `build`, `test` or `automation` |
| `outcome` | `passed`, `failed`, `partial` or `unknown` |
| `finished_at` | Integer seconds since the Unix epoch, no later than the check |

Keep files at or below 2,048 bytes. Omit logs, extra keys, escapes and nested
data. Use a folder and files you own that others cannot write to. The scanner
skips hidden files, subfolders and symlinks. Stay within 256 results and
1,024 directory entries. Exceeding those limits suppresses the scan.
Duplicate IDs are excluded and each conflicting ID counts once as unknown.
Rejected files have no reliable date and can make period counts incomplete.
A scan expires after one check interval. Use **Check now** to refresh,
**Pause** to stop and **Clear** to forget the source. Original files remain.

## Make it yours

On first launch, **Quick start** lets you choose what appears in the menu bar.

| Preset | Meters |
| --- | --- |
| CPU only | CPU |
| Essentials (default) | CPU, memory, SSD |
| Performance | CPU, memory, GPU, network |

Choose any combination of the eight meters. Keep at least one so you can
reopen the dashboard. Changes take effect immediately and stay in this
profile. Choose **Done** to mark setup complete. If Quick Start cannot
save that choice, check write access to the profile and click **Done**
again. To reopen the guide manually, choose **Quick start** from the
dashboard’s ellipsis menu.

Click a meter to inspect it, then choose **Open dashboard** for history.
Right-click a meter to adjust the menu bar, enable Open at Login in the
default profile, or quit.

For a quieter menu bar, choose **Icon only** in Quick Start or the meter’s
right-click menu. Hover over the icon to read the selected meters. Under
**Meter readings**, switch memory between percent and GiB, SSD between
percent used and space available, and network between receive and send rates.
The menu bar can show CPU temperature in Celsius or Fahrenheit. Charts and
sensor details keep their original Celsius scale.

Hover over the RAM meter or open its details for the current macOS memory
pressure level. A high percentage of RAM in use can coexist with normal
pressure. If macOS supplies no recognized pressure level, the meter shows
it as unavailable.

The dashboard remembers the last history range for each profile. The 7-day
and 30-day charts use 10-minute and 30-minute averages respectively. The
summary uses individual readings, so a short peak can exceed the highest
plotted average. Empty intervals indicate missing samples.

Use the arrows above the graph to visit earlier or later periods with saved
readings. The dates stay fixed as new samples arrive. Choose **Back to now**
to resume following the latest readings.

### Choose how long to keep hardware history

Open the dashboard’s ellipsis menu and choose **Hardware history**.
The default is **Keep indefinitely**. To expire old samples, choose
**Keep 30 days**, **Keep 90 days** or **Keep 365 days** and confirm.
Shortening retention can permanently remove earlier readings. Export a
hardware report first if you need a summary.

Cleanup runs in batches as new samples are saved. Older readings may
remain for a while. If cleanup pauses after a clock change, check the
Mac’s date and time before reviewing the retention setting. **Clear
history…** removes hardware samples without changing your chosen policy.

### Transfer hardware history

In the source profile, open the dashboard’s **…** menu or right-click
a meter and choose **Transfer hardware history…**. Check the profile in
the window title. Set **From** and **Through** for up to 365 days and click
**Export…**. Save the unencrypted `.jsonl` file somewhere private.
The hardware report CSV contains summary statistics and cannot be imported.

Open **Transfer hardware history…** in the destination profile. Choose
**Preview file…** and check the filename, destination profile, sample count
and date range. Click **Import missing minutes** only for a trusted Ops Local
file up to 768 MiB. Preview it again if the file changes or you clear the
destination history. If the import pauses, check the Mac’s clock and the
destination profile’s retention setting.
The preview counts all samples in the file. The final totals show how many
were added, already present or outside the profile’s retention period.
Existing minutes stay intact even if some readings are missing.
**You cannot undo individual additions.** Use a separate profile if you
want to keep readings from different Macs apart.

### Explore your timeline

Select **Timeline** on the dashboard or right-click a meter. Pick a date
to see a day by hour or seven days by day. Expand an interval to inspect
readings and gaps. **Minutes** compares the saved sample count with the
number of possible minute slots. Local calendar boundaries include short
and long days when clocks change.

Commit counts appear for folders you explicitly choose. If you opt into
AI quota history, the timeline marks recorded hourly peaks of weekly
limits. A peak is a point-in-time quota reading. Events in the same
interval do not establish authorship or explain what caused a spike.

Expand **AI sessions** for the selected day or seven days. **Session
activity…** manages Claude Code, Codex and Antigravity CLI. **Gemini CLI
sessions…** manages Gemini separately. The summary uses enabled local scans
from the last 30 days. Look for partial date coverage, missing token counts
and stale scans. A session can have many events. **Hide empty intervals**
doesn’t change these totals.

Use **App activity…** and **Workflow results…** to connect optional sources.
App estimates use the latest sampled totals grouped by the start of each
saved hour. Workflow results use the run’s finish time. Partial or unknown
outcomes and rejected files can mark a period incomplete. The timeline
doesn’t assign undated errors to a particular run. Expand a row to check for
missing coverage. **Hide empty intervals** keeps rows with only app time
or workflow results.

### Connect local Git folders

In **Git activity**, choose **Add repository…** and select a trusted local
repository root. Add up to eight per profile. The chart counts commits
reachable from local branches in seven rolling 24-hour windows, through
the last complete minute. All contributors and merges are included.
A commit reachable from multiple branches in one checkout counts once.
Separate clones count separately. The timeline uses local calendar dates,
so its daily totals can differ.

Git requires Apple Command Line Tools or Xcode in the standard location.
Regular owned repositories are supported. Linked worktrees, shallow clones
and repositories with object alternates are excluded. Unavailable, timed-out
or oversized reads (over 50,000 commits per checkout per period) leave an
incomplete result. The app never fetches or pushes. **Forget** removes
the stored selection without changing the repository.

Ops Local checks the identity of both the repository root and its `.git`
directory before and after reading commits. If an older selection shows
**Unavailable**, or either directory was replaced, first check that you
trust the current repository. Click **Choose again…**, select the same
path and click **Confirm repository**. For a new location, use **Forget**
and then **Add repository…**. After installing the Git tools or fixing a
temporary access problem, click **Refresh** to retry the read manually.

### Save automatic reports

Open **Reports** to preview yesterday or the last Monday–Sunday week.
Turn on **Daily** or **Weekly** to save completed periods automatically.
**Include Git totals** is a separate choice. Each profile keeps up to
30 daily and 12 weekly reports. They remain on this Mac.

While running, Ops Local checks each enabled schedule about every five
minutes. It considers only the most recent completed day or week, even
after a long break. **Empty periods are skipped.** A new snapshot needs
at least one hardware sample or, with Git totals enabled, at least one
confirmed commit. A measured zero such as 0% CPU counts as a sample.

You can preview an empty period manually. Importing hardware history
triggers another check of the latest completed periods. If selected Git
folders returned zero commits and there were no hardware samples, Ops
Local can check that empty period again after an hour.

If the daily or weekly list is full, a new snapshot can replace the oldest
only if its period ends later than the newest saved period. Otherwise,
saving for that schedule pauses to protect newer reports. Check your Mac’s
clock and time zone. Saving resumes
when a newer period qualifies. You can still preview reports during this
pause. Quit the profile to stop checks.

**Preview yesterday** and **Preview last week** compare hardware means
with the immediately preceding day or Monday–Sunday week in local history.
Saved reports use the adjacent saved report in the same time zone. If it
is missing, the comparison stays unavailable. Git counts are shown separately.

Each metric needs readings in at least 80% of the minute slots in both
periods. The comparison also requires coverage within 10 percentage points.
These checks use each period’s actual length, including clock changes.
Missing readings are excluded. A change from 40% to 45% is shown as an
increase of 5 percentage points.

Saved reports are snapshots. **Open in Timeline** uses currently available
history and selected folders for the same period in the same time zone.
The AI session summary comes from current scans and can change independently.
Changing the selection or clearing history can change that view. **Clear
reports** removes snapshots and resets report scheduling for this profile.

### Set up your dashboard

Right-click a meter and choose **Customize dashboard…** to hide or reorder
tiles, choose two to four columns, switch between sent and received traffic,
or hide the AI connections.
Dashboard choices are saved per profile and are independent of the menu bar.
Use **Restore Mac layout** to reset the hardware view while keeping Home.
The CSV report lets you select sent and received rates separately.

Open **Dashboard layouts…** from the dashboard’s **…** menu or a meter’s
right-click menu. You can also choose **Layouts…** in Customize dashboard.
Use **Preview preset** to try **Mac essentials**, **Development** or
**Default**. To share display choices between profiles, follow these steps.

1. Check the source profile in the window title. **Export current…** saves
   a dashboard-only JSON file (version 1) by default. Select **Include pill
   appearance in export** first for version 2. This adds the pill mode,
   theme, background opacity, Used or Left choice and provider colors.
   If appearance is unavailable, uncheck the option to export just the dashboard.
2. In the destination profile, choose **Import…** and preview the file
   (up to 4 KB). Review Home and This Mac before choosing **Apply layout**.
   For version 2, **Apply pill appearance** is a separate choice. You can
   apply either part alone. **Clear preview** discards pending choices.
3. Use **Undo layout** or **Undo pill appearance** before quitting. A later
   change to the corresponding settings can prevent undo.

Both formats leave menu meters, activity, collection settings, pill position,
visibility, provider order, limit windows and warnings in the destination
profile unchanged.

Open **Diagnostics** to check hardware availability and history writes.
Under **Activity collection**, inspect app, workflow and session checks.
A recent app check can add no time. A completed workflow scan can return
no results. Choose **Manage…** to review the source. These summaries use
the latest available state without starting a scan. Under **Optional AI
tools**, use **Check files** after installing a CLI. Sign-in and account
limits require separate checks.

**Alerts** lets you enable individual CPU, memory, disk, temperature and
low-battery thresholds. All start off. After ten seconds of sustained
readings, Ops Local shows a temporary banner on this Mac. The reading must
recover by three percentage points or three degrees before another alert,
with a five-minute minimum between notifications. Battery alerts only apply
when discharging.

### Track AI limits

Open **AI usage** and choose a reported 5-hour, daily, weekly or 30-day
window. A 30-day limit is a fixed duration. Each provider may expose only
some windows. Choose **Connections…** for a manual Codex or Antigravity check.
Use **Automatic checks…** to opt into recurring checks for either CLI, the
[Claude Code status line](CLAUDE_CODE.md) or Claude Duet’s open Usage panel.
See the [connection guide](AI_SETUP.md) for permissions and troubleshooting.

Readings expire at reset or after 15 minutes, whichever comes first.
Missing, failed or expired readings cannot establish that any allowance
remains. The weekly pace estimate assumes a constant rate and needs a known
reset with at least a day elapsed. Duet does not supply that projection.

Open **Pill settings…** and enable **Show pill**. Choose Icons, Compact or
Expanded and show Used or Left. Select and reorder providers, change colors,
set the warning percentage used, choose the appearance and background opacity,
and toggle **Keep on top**.

Choose a **Default limit** for the pill and AI usage. Beside each provider,
keep **Default**, pick a window or choose **Highest** to follow the
active limit with the greatest percentage used. For example, select a
5-hour default and choose the weekly window for Duet, which only reports weekly
usage. **Use default for all** clears overrides. Visibility checkboxes affect
only the pill. Hover over a gauge to confirm its window and reset time.
Drag the dotted handle to move the pill or use **Reset position**.
Click a gauge to open that provider. The × hides the pill.
The pill can stay visible after closing the dashboard. Hiding it never
disables checks or clears history.

For local token counts, turn on **Show local model activity** in **Pill
settings…**. You can then hide all provider gauges. Re-enable a gauge before
hiding the local indicator. Click the indicator to open **Ask AI**, choose
**Local model** and enable [counting for this run](#connect-a-local-model)
before sending. Hover for input and output totals and reply coverage.
**Counting off** means the indicator is visible but counting is disabled.
These counts stay out of quota history.

Quota history requires its own opt-in. The chart shows observed percentage
peaks over 24 hours, seven days or 30 days, including the current partial
hour. Gaps mean there was no observation. Peaks cannot establish token
counts or costs. Switching accounts in the same profile combines readings.

### Check for updates

Choose **Software updates** in the right-click menu or dashboard options.
Check manually or opt into daily checks while the app runs. Downloads open
in the browser. For Developer ID builds, **Verify app** checks the extracted
app against the expected version, signing team and notarization before manual
replacement in Finder. Local ad hoc builds lack a publisher identity.

### Compare periods and save a report

The chart compares the selected metric with the immediately preceding
period of the same length. For example, a 24-hour chart compares its mean
with the prior 24 hours. Each period needs at least two readings for that
metric. Gaps are excluded. Compare the reading counts with the available minute slots,
especially if the Mac was asleep. The comparison never skips back to an older populated period.

Choose **History options (…) → Hardware report** to see a snapshot of the
current chart period. Check the source profile in the report title and
save dialog. The selected menu meters are checked by default.
Choose any metrics and click **Save CSV**. Each row shows the measurement
unit, count, low, mean and peak. A missing reading exports as a blank cell.
The time bounds in the file use UTC. Open the report again to refresh it.

On a Mac with a built-in battery, click the battery meter for the current
power source and charging state. Where macOS provides an estimate, the
meter distinguishes time remaining from time to full. Choose **Meter
readings → Battery → Time estimate when available** to use that estimate
in the menu bar. When no estimate is available it falls back to the charge
percentage. This choice is saved per profile.

### Reuse a question

In **Ask AI → Shortcuts**, try an example or write your own question in the
editor and open Shortcuts to name and save it. You can keep 20 questions per
profile. Pin up to four favorites to the top, or use the pencil to edit a
name or question without changing your current draft. **Use** fills the
editor. Review the preview before choosing Send.
Saved questions exclude answers and attached CPU and RAM readings.
A reading expires after 30 seconds. Refresh or remove it before sending
or copying the preview.

Hardware monitoring works without signing in. The first CPU reading needs
two samples. A dash means no reading is available. For example, a desktop
Mac usually has no battery and some laptops have no fan. Menu bar values clear after ten seconds without a fresh live sample.
The dashboard flags delayed saved samples after three minutes.

Choose **Show AI options** if you want to connect your own tools. When
Codex or Antigravity is missing, **Setup…** opens the
[offline setup guide](AI_SETUP.md). Opening the guide does not start a tool.

Version 0.1.1 keeps RAM and SSD history from older installations intact.
New RAM readings subtract reclaimable cache and available storage includes
macOS’s estimate of reclaimable space. The SSD detail shows raw free space
separately. If the estimate is unavailable, the menu falls back to raw free
space. The history chart leaves missing adjusted readings blank.

## What you get

- CPU, RAM, storage, GPU, network, battery, temperature and fan meters, with recent graphs. The menu sampler runs about every two seconds and checks sensors about every five seconds.
- Local numeric history, one sample per minute while running. The dashboard has one-hour, one-day, one-week and 30-day windows. Samples stay until you clear them or enable [automatic expiry](#choose-how-long-to-keep-hardware-history). Data already pruned by earlier versions cannot be recovered from the app. The dashboard menu includes Clear history.
- Process names for the live top CPU and memory lists only. Network measurements use cumulative interface counters, never packet contents. Hardware support varies. CPU and GPU temperature keys are currently mapped for M5-family systems. Missing sensors appear as unavailable.
- Optional AI usage. **Codex** and **Gemini via Google Antigravity** use the signed-in command-line tools on your Mac when you click Check usage or enable automatic checks. Choose a trusted installation if discovery fails. Saved paths persist across launches. Codex uses the same choice for quota and Ask AI. The Claude Code choice controls Ask AI, independently of the status-line snapshot. **Use automatic** forgets a choice. A missing saved tool fails closed. The five-hour timer comes from the reported reset deadline. A full rolling window is marked ready only while its reading is fresh. The Gemini web app has separate limits. [Claude Code setup](CLAUDE_CODE.md) uses an opt-in local status line.
- **Ask AI** previews a request before sending it to Codex, Claude Code or a local model. A CPU and memory summary is optional. Use Copy for another AI to handle other services yourself. Check usage and Ask AI are separate. Only Ask AI submits a prompt, which can use allowance or incur charges. Some CLI versions and organization policies may block these features.

Read [Privacy](PRIVACY.md) for storage and removal instructions. No developer's personal dashboard, login, database, conversation archive or external integrations are needed.

## Connect a local model

Start an OpenAI-compatible chat server you trust on this Mac. In **Ask AI**,
choose **Local model** and enter the server’s port and exact model ID. Ops
Local uses the chat completions endpoint on 127.0.0.1. The local connection
expects an endpoint that accepts requests without an API key. Settings are
entered per Ask window. Review the message and click **Send to local model**
to make a request. Each request starts a fresh conversation.

After a local reply, Ops Local shows the input and output token counts the
server reported. A missing or inconsistent count can show as unavailable
while the answer remains visible. **Count tokens until I quit Ops Local**
is off by default. Enable it before sending to total new replies in this
profile process. Only replies reporting both counts contribute. The display
shows how many replies qualified. Home’s **AI sessions** widget also shows
this run’s counts within the selected period. Turning the switch off or quitting clears
the totals. Closing the Ask window alone leaves counting enabled.

## AI tools installed through NVM

Choose the trusted `codex`, `claude` or `agy` file inside the Node version’s
`bin` folder. In the file picker use **Command-Shift-G** to enter a path
such as `~/.nvm/versions/node/`. When the chosen tool starts with exactly
`#!/usr/bin/env node` outside the standard CLI search paths, Ops Local
can run it with the native `node` executable next to the selection. The
tool itself may be an npm symlink. The sibling runtime must be a regular
Mac executable owned by your user or root. Its directory and file cannot
be group or world writable. Choose only a distribution you trust.
If you switch versions or uninstall a selected tool, choose the new path.

Automatic discovery keeps using its fixed system and Homebrew search
paths. Shell profiles, nvm initialization scripts and arbitrary directories
are never added to the child process environment. Shell-based Node
wrappers with custom flags need a compatible runtime on the fixed path.

Use **Option–Left Arrow** or **Option–Right Arrow** in an open menu panel
to inspect past chart readings. Press **Escape** to return to the live reading.

## Clean build rehearsal

Run `scripts/preflight.sh` to check tool availability without installing anything.
From a Git checkout, `scripts/verify-clean.sh` exports the committed tree and runs
the test and packaging scripts using a temporary home and system tools. It
extracts the local ZIP, checks the checksum and signatures, inspects both
executables and runs the packaged `--check-install` command using disposable
SQLite storage. The rehearsal does not require CLI logins or provider requests.
The output stays in the reported directory inside `.build`.

A recipient with Python 3 and a preview ZIP can check that exact archive
without a Git checkout or a build. Obtain the verifier and the archive's
SHA-256 sidecar through a trusted channel.

```sh
python3 -B scripts/verify-preview.py Ops-Local-0.10.3-arm64-local.zip Ops-Local-0.10.3-arm64-local.zip.sha256
```

It checks the archive entries and signatures before running the packaged
SQLite and synthetic status-line checks in a private, temporary home with
network access disabled. The ad hoc signature verifies bundle integrity.
Publisher provenance relies on how you obtained the expected checksum.

A same-Mac rehearsal cannot verify Gatekeeper behavior on another computer.
Before distribution, use a clean Apple silicon Mac with a fresh macOS user.
Build from source with no CLI installed, launch the dashboard, dismiss Quick
start, check the eight meter choices and inspect history after two minutes.
Verify that a missing AI tool offers setup and that closing Ask before Send
leaves the provider untouched. Closing Ask during a request cancels queued
work, closes its pipes and stops the direct CLI process Ops Local launched.
Text already delivered to a provider remains with that provider.
Test launch at login only after opting in, then switch it off. For release
binaries separately check the notarized download with Gatekeeper.

## Profiles

From Home or a meter’s right-click menu, choose **Profiles…**. Enter a name
and choose **Create & open**, or select **Open** beside an existing profile.
Each runs as a separate copy with its own menu bar controls, history,
widgets, source selections and schedules. **Already open** means you can use
that copy’s meter. Closing the picker leaves all copies running. Quit each
profile separately. Multiple enabled profiles can check the same signed-in
account independently.

Right-click a meter to check the profile name at the top of the menu
before changing settings or quitting. Named profiles also show their name
when you hover over a meter. The profile picker verifies that the support
folder and selected profile are the same directories when the new copy
opens. If either changed, check the folders and use **Refresh** in the
picker before trying again.

You can also start a profile from Terminal. From the app’s folder, run
`"./Ops Local.app/Contents/MacOS/OpsLocal" --profile rehearsal`. Profile names
are case-insensitive and use up to 32 ASCII letters, digits, underscores or
hyphens, beginning with a letter or digit. Launch without this argument to use
your default settings. A profile named `default` is a separate named profile. Each named profile has its own directory under
`~/Library/Application Support/Ops Local/Profiles`. Only one session can use
the same profile at a time. Only the default profile offers Open at Login. The same
macOS account still supplies installed tools and provider
sign-in when you explicitly use a connector.

## Source ZIP

Run `scripts/source.sh` from the Git checkout to build the source ZIP and
checksum from a clean commit. On a second Mac, extract the source ZIP,
open Terminal in the extracted folder and run `scripts/install-local.sh`.
The installer can build from the extracted files without Git history. The ZIP
contains no local build directory, settings, user records or signed binaries.
Run `scripts/verify-clean.sh --source-zip` to verify the ZIP against the
committed source and build the extracted contents without Git metadata.

## Packaging and release

The build uses Swift, AppKit, SwiftUI, SQLite, IOKit and a bundled read-only sensor helper. Run builds from a clean checkout. The package script creates an icon, signs the helper before signing the app, inspects bundle contents, and writes a ZIP and SHA-256 checksum to dist. Test builds and local data stay outside the package.

For public binary distribution, use a Developer ID Application identity that you control via the OPS_SIGN_IDENTITY environment variable. Review the [Apple distribution guide](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution). The script does not submit anything for notarization. A maintainer must notarize and staple the app, rebuild the ZIP and checksum, and verify Gatekeeper on a fresh Mac before release. Never distribute secrets or signing credentials. See [acknowledgements](NOTICE.md).

## License

Ops Local is released under the [MIT License](LICENSE). See the
[third-party notices](NOTICE.md) and [contribution guide](CONTRIBUTING.md).

## Maintainer release checks

Keep local previews separate from the public download. Run the clean rehearsal
from the committed source ZIP and verify the release version before signing.
A Developer ID build needs matching signatures on the app and its sensor helper.
Check that candidate with `scripts/audit.sh --signed '/path/to/Ops Local.app'`.
Apple notarization and stapling are separate, authorized release steps.

After notarization, validate the staple and assess the app with Gatekeeper.
Use the following command only with that already stapled app.

```sh
scripts/finalize-release.sh '/path/to/Ops Local.app'
```

It checks the app, creates the updater-compatible ZIP and SHA-256 sidecar
in `dist/`, and verifies the extracted copy. This step does not upload files.
Review both the signed binary and source checksums before publishing.
