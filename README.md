# <img src="Resources/MersuMeter.svg" width="40" height="40" alt=""> Meter

A menu bar app for subscription and API usage. It shows what is used and when it resets, and turns the text red when the current rate would run the allowance out before the reset.

Built for macOS 14 and later. Single Swift target, no dependencies.

## What it reads

| Provider | Source | Needs |
| --- | --- | --- |
| Claude | Claude Code's own `/usage` (plan limits and usage credits) | Claude Code signed in |
| Synthetic | `GET https://api.synthetic.new/v2/quotas` | API key |
| OpenCode Go | `GET https://opencode.ai/inference/go/v1/usage` (falls back to `/zen/go/v1/usage`) | API key |
| OpenRouter | `GET https://openrouter.ai/api/v1/key`, then `/api/v1/credits` when the key has no limit | API key |

Any other provider can be added with a shell command that prints JSON, see [Custom providers](#custom-providers).

Synthetic's allowance regenerates rather than resetting: it drops 2 percentage points every 202 minutes, fully regenerating over a week, and the API reports current usage along with the next regeneration in `nextRegenPercent` and `nextRegenAt`. Meter shows that as `Drops 2% in 3h 9m · about 63h 45m to 50%` and leaves out the pace warning, since the average rate of a refilling window does not predict running out the way a reset does. The target is 50% above 60% usage, 25% above 40%, and 0% otherwise; at 0% usage the ETA is omitted. The estimate counts whole 2-point drops and assumes no further usage. Right-click the menu bar item and choose **Get ETA for Synthetic** (shown when a Synthetic key is saved) to open a window with the current usage bar and a target slider.

### Claude

Meter asks Claude Code itself, so the numbers are the ones Claude Code got from Anthropic. It runs `/usage`, which Claude Code answers from its own signed-in session:

```bash
claude -p "/usage" --no-session-persistence --output-format json
```

That command never reaches a model. The envelope it prints says `num_turns: 0` and `total_cost_usd: 0`, and its `result` text is the same lines the `/usage` panel shows: the session, the week, and any per-model week. Meter reads only that text. It does not touch `~/.claude`, does not write a settings file of yours, and never reads a credential: Claude Code does its own request and reports what the response said.

Because a reading costs nothing, Meter runs it at launch, when you open the panel, when you press refresh, and on a timer. See [When it reads](#when-it-reads) for how often.

There is no cache. Every number in the menu bar and the panel came from a reading taken in the last few minutes, and when a reading cannot be taken the menu bar says why: `Logged out`, `No Claude Code`, `No limits`, `Press refresh`.

A copy of Claude Code too old to print plan limits from `/usage` falls back to a print-mode request:

```bash
claude -p ok --output-format stream-json --verbose --no-session-persistence
```

That one counts as usage: its stream carries a `rate_limit_info` event with `unifiedWindows.five_hour` and `unifiedWindows.seven_day`. Meter spends it only when you ask, at launch, when you open the panel, when you press refresh or when the screen comes back, never on the timer.

Meter also writes a settings file of its own at `~/Library/Application Support/Mersu Meter/claude-statusline.json`. Starting a session with `claude --settings "$HOME/Library/Application Support/Mersu Meter/claude-statusline.json"` puts the session and week limits, and whatever status line you had before, in the footer of Claude Code's own window. The menu bar does not depend on it.

The Claude Code CLI has to be signed in (`claude auth login`), which is separate from signing in to Claude.app.

### Claude usage credits

Usage credits (Anthropic's new name for extra usage) are the pay-as-you-go overage balance a Pro, Max, Ultra, Team or Enterprise subscription can use after a plan limit is reached. These are the subscription's usage credits, not Claude Platform / Console API credits.

Meter reads them the same way it reads plan limits: from Claude Code's own `/usage`, with no credential read and no direct call to Anthropic. `/usage` is run with `--output-format stream-json --verbose`, whose assistant event carries a structured `usage_report`. Its `rate_limits.extra_usage` block has `is_enabled`, `used_credits`, `monthly_limit`, `utilization` and `currency`, with amounts in minor units (cents for USD), as Anthropic documents for the Agent SDK's `SDKUsageReport`. The same report's `rate_limits.limits` rows also give exact reset timestamps for the session and week windows, including model-scoped weeks.

On copies that print the usage-credits row in the `/usage` text instead, Meter also reads that: a `Usage credits` header over `$12.34 / $50.00 spent`, or a line like `Extra usage: 12.34 / 50.00 USD spent`.

While usage credits are on, Claude's panel shows a `Usage credits` row with the share spent, `$12.34 of $50.00 spent`, and the reset time when one is reported. When no monthly limit is set, there is no bar or percentage, only how much has been spent. With usage credits off, no row is shown, matching `/usage`. The CLI prints the same row with the remaining percent and remaining dollar amount, and `--json` includes `amount_spent`, `amount_limit`, `amount_remaining`, `currency` and `uncapped`.

More than one copy can be installed, and an old one may not understand the flags above. Meter tries them in turn once, at launch, and stays with the first that answers: the login shell's `claude`, then the usual install paths, then the copy inside Claude.app. The Logs window says which one it picked and why the others were skipped.

Settings → Claude Code → Show Claude Code usage turns all of it off. With the switch off, Meter never looks for the CLI, never runs it, and shows no Claude row, so removing Claude Code from the Mac leaves nothing behind in the app.

### API keys

Keys are stored in your own Keychain, under `dev.bgenc.mersu.meter`, one item per provider. They are used only for the read-only request in the table above. `providers.json` holds provider names and endpoints, never keys.

## Pace

For each window, Meter assumes the average rate since the window opened holds. It compares the time left before exhaustion with the time left before the reset. If the first is shorter, the numbers turn the warning color; otherwise they stay in the normal menu bar color. The first 30 minutes of a window are ignored, because an average over minutes says nothing.

`used` at or above 90% is warned about regardless of pace. The warning color is set in Settings → Appearance.

## Usage chart

Right-click the menu bar item and choose **Usage Chart…** for the history in a window. Every reading Meter records, in the app or in the CLI, is a sample, and the window draws the samples as an interactive chart.

- **From** and **To** pick the days to show. The chart opens on the last seven days, or on whatever there is when the history is shorter.
- The list on the left ticks which providers and windows to draw, and each keeps its own color.
- **Per sample** plots every reading. **Per day** plots one point a day: the last reading of the day for *Cumulative*, or what the day used for *Added*.
- **Cumulative** draws the level each reading reported. **Added** draws a column for how much was used since the reading before it, or during each day, so a reset or a refill adds nothing rather than counting backward. Columns of different windows that fall at the same moment sit side by side.
- The Y axis is **Full**, from zero up to the highest value in view, or **Focused**, which fits the axis to the range the values themselves cover so small changes show clearly.
- Hovering draws a crosshair and lists every visible window's value at that moment.

Windows with no cap, like usage credits, are drawn as the money spent instead of a percentage. History holds two weeks of samples, so that is the most the chart can show.

## Alerts

An alert fires when a window turns red: 90% or more used, or the average rate since the window opened would run the allowance out before it resets. A window fires once when it turns red, and again after **Remind** minutes while it stays red. A window that stops being red, because it reset, starts a new alert the next time it turns red.

Settings → Alerts picks what happens:

- **Notification** sends a macOS notification with a sound. The first time it is on, macOS asks whether Meter may send notifications.
- **Popup** opens a small window in the middle of the screen saying which window turned red and why.
- **Warning mark in the menu bar** puts a warning triangle before the menu bar numbers while any window needs attention, so a red window that is hidden from the menu bar still shows.
- **Shell command** runs a command once per alerting window, with the alert in its environment and on its standard input.
- **Remind** sets how often a window that stays red fires again, from once while it stays red up to every day.
- **Test** sends a made-up alert through every channel that is on: the notification, the popup, the shell command, and the warning mark, which shows in the menu bar for a few seconds.

The settings live in `~/Library/Application Support/Mersu Meter/alerts.json`:

```json
{
  "command" : "terminal-notifier -title \"$METER_ALERT_TITLE\" -message \"$METER_ALERT_BODY\"",
  "menuBarMark" : true,
  "notification" : true,
  "popup" : false,
  "repeatMinutes" : 0
}
```

The app reads the file again on every refresh, and at once when the CLI says it changed, so a change made with the CLI applies straight away.

### Alert command

The command runs through `/bin/sh -c` with 30 seconds to finish. `/opt/homebrew/bin`, `/usr/local/bin` and `~/.local/bin` are added to `PATH`, because an app started from Finder does not inherit the shell's. The exit code and the first lines of its output go to the log.

| Variable | What it holds |
| --- | --- |
| `METER_ALERT_PROVIDER` | provider id, like `claude` |
| `METER_ALERT_PROVIDER_NAME` | provider name, like `Claude` |
| `METER_ALERT_WINDOW` | window id, like `seven_day` |
| `METER_ALERT_SHORT` | short name, like `wk` |
| `METER_ALERT_LABEL` | window label, like `Week` |
| `METER_ALERT_USED_PERCENT` | percent of the allowance used |
| `METER_ALERT_REASON` | `running_out` when the rate is what turned it red, or `high_usage` at 90% and above |
| `METER_ALERT_TITLE` | provider and window, like `Claude Week` |
| `METER_ALERT_BODY` | one sentence saying what happened |
| `METER_ALERT_MESSAGE` | title and body together |
| `METER_ALERT_RESETS_AT` | reset time, ISO 8601, when known |
| `METER_ALERT_RUNS_OUT_IN_SECONDS` | time until the allowance is gone, when known |

Standard input carries the same alert as JSON:

```json
{
  "alert" : { "provider" : "claude", "window" : "seven_day", "used_percent" : 92, "reason" : "high_usage", "..." : "..." },
  "generated_at" : "2026-12-27T08:38:33.123Z",
  "schema_version" : 1
}
```

## Build

```bash
./scripts/build.sh          # builds build/Mersu Meter.app
open "build/Mersu Meter.app"
```

The bundle is ad-hoc signed, which is enough for login items and Keychain items on this machine. GitHub Actions builds the same way and verifies the bundle signature on every push to `main` and pull request (`.github/workflows/ci.yml`). Because an ad-hoc signature changes with every build, macOS asks for Keychain access again after each rebuild; a development build loads all stored keys once at startup and keeps them in memory for that run. Release builds are signed with a Developer ID and read a key from the Keychain only when a provider needs it.

The app icon is `Resources/AppIcon.icns`, which `build.sh` copies into the bundle under the name `Info.plist` gives in `CFBundleIconFile`. It is drawn from `Resources/MersuMeter.svg`; `scripts/make-icon.sh` regenerates the icns from that SVG with `rsvg-convert` and ImageMagick, which only that script needs.

The build embeds [Sparkle](https://sparkle-project.org) 2.10.1 for updates. It is not committed: `scripts/fetch-sparkle.sh` downloads the pinned release into `Vendor/`, checks its SHA-256 first, and `build.sh` calls it when `Vendor/` is empty. That first build needs the network; after it, builds are offline.

## Command line

Settings → Command line has an **Install** button that adds a `mersu-meter` command to your PATH: a small wrapper that runs the app binary with `--cli`, placed in the first writable directory among `/opt/homebrew/bin`, `/usr/local/bin` and `~/.local/bin`. **Remove** deletes it again. Because it runs the same signed app binary, it reads the same `providers.json` and Keychain items without another copy of the program, and updates with the app. If the app is moved, press **Reinstall**.

```bash
mersu-meter                    # every configured provider
mersu-meter claude             # Claude Code limits and usage credits
mersu-meter openrouter         # one provider
mersu-meter claude openrouter  # several providers
mersu-meter list               # configured providers, no reads
mersu-meter rate               # how fast each window is being spent
mersu-meter rate --csv         # the samples behind the rate, as CSV
mersu-meter alert              # what alerts do right now
mersu-meter alert notification on popup on
mersu-meter alert command 'terminal-notifier -title "$METER_ALERT_TITLE" -message "$METER_ALERT_BODY"'
mersu-meter --json             # machine-readable output
mersu-meter --help
```

Providers can be named by id, kind or name (`claude`, `synthetic`, `opencode`, `openrouter`, or a custom provider's id). With no provider named, every configured provider is read. The `Show Claude Code usage` switch is honored: while it is off, Meter does not run Claude Code from the app or the CLI.

Reads are live, like pressing refresh in the app. Claude Code is still asked only through its own `/usage` command, with the non-paying setting, so the CLI never spends a model turn.

Text output lists each window with used and remaining percentages, reset time, and for money windows the amount spent, cap and remaining amount:

```text
Claude (claude) — Claude Code · updated just now
  Session (5h): 12% used · 88% left · resets in 3h 51m
  Week (wk): 54% used · 46% left · resets Wed 23 Dec 08:00 · warning
  Usage credits (credits): 24% used · 76% left · $12.05 of $50.00 spent · $37.95 left
```

`--json` (or `--format json`) prints one object with `schema_version`, `generated_at` and `providers[]`. Each provider has `id`, `name`, `kind`, `ok`, `error`, `source`, `captured_at` and `windows[]`. Each window has `id`, `short`, `label`, `used`, `used_percent`, `remaining_percent`, `resets_at`, `resets_in_seconds`, `period_seconds`, `detail`, `needs_attention`, `pace` and, when the window is measured in money, `amount_spent`, `amount_limit`, `amount_remaining` and `currency`. A window with no cap has `uncapped: true` and null percentages, because there is no bar to draw. Numbers keep the value they were reported with, so a 29% reading is `29` and not `28.999999999999996`.

Exit status is `0` when every requested provider answered, `1` when at least one could not be read (the JSON and text still include the others and the error), and `2` when the command line was not understood.

### Rate and history

`mersu-meter rate` answers how fast a window is being spent, for an automation that wants to hold itself to a pace. Meter records a sample of every window each time it reads, in the app and in the CLI alike, so the rate is measured from the same readings the menu bar saw. `rate` (also spelled `history`) reads every provider live, adds that reading to the log, and measures each window:

```text
Acme (acme) · updated just now
  Session (5h): 13% used · recent 6.6%/h over 46m · average 6.2%/h · safe 29.3%/h · runs out in 13h 19m · resets in 2h 59m
  Week (wk): 30% used · recent 0.5%/h over 51m · average 0.25%/h · safe 1.46%/h · runs out in 5d 20h · resets Tue 29 Dec 02:50
```

- `recent` is percent of the allowance per hour, measured across the readings in the last hour. `--lookback 30m`, `2h` or `7d` changes that. A drop starts the measurement over, because a window that reset or refilled has not spent anything backward.
- `average` is the rate since the window opened, the one the app's pace warning uses. It is left out for the first 30 minutes of a window, for windows that refill at their next mark like Synthetic, and for windows with no cap.
- `safe` is the fastest rate that still lasts until the window resets: whatever is left divided by the time to the reset.
- `runs out` is when the allowance would be gone at the recent rate.

`--window` narrows the output to one window, by its id or its short name: `--window wk`, `--window seven_day`, `--window 5h`.

`rate --json` carries the same windows as a plain read, at full precision, each with a `rate` object: `recent_percent_per_hour`, `recent_amount_per_hour` for windows measured in money, `recent_over_seconds`, `recent_samples`, `average_percent_per_hour`, `safe_percent_per_hour`, `runs_out_in_seconds`, `runs_out_at` and `lasts_until_reset`. Anything that cannot be worked out yet is null.

`rate --csv` prints the recorded samples instead, one row per reading, oldest first, and takes no new reading:

```csv
date,usage
2026-12-27T08:38:33.123Z,29
2026-12-27T08:39:33.100Z,29
2026-12-27T08:40:33.087Z,31
```

Dates are ISO 8601 in UTC and `usage` is percent of the window's allowance. With more than one window in the output, `provider` and `window` come before `usage`. `--days 1` shortens the span, a week by default. Windows with no cap have no percentage to log, so CSV leaves them out, and their spend per hour is in the JSON.

Samples are kept as the provider reported them, so the history is as fine-grained as the number behind it. Claude comes in whole percentage points from `/usage`, Synthetic in about ten decimals, and OpenRouter in dollars, which the JSON carries as `amount_spent`.

The samples live in `~/Library/Application Support/Mersu Meter/history.txt`, CSV with a header, and `history-old.txt` holds the week before. A file fills for a week, then becomes the old one and the week before it is deleted, so there is always a full week to read and never more than two. Deleting either file is safe. A reading that repeats the last one for the same window within 30 seconds is not written twice, so a tool asking for its rate in a loop cannot fill the week's file.

### Alerts from the command line

`mersu-meter alert` reads and changes the [alert settings](#alerts), so a script or an AI agent can set them up. With no arguments it prints what alerts do now; `--json` prints the same as an object. Each setting is a key and a value, and several can go in one call:

```bash
mersu-meter alert notification on popup on mark on
mersu-meter alert command 'say "$METER_ALERT_MESSAGE"'
mersu-meter alert repeat 60
mersu-meter alert test       # a made-up alert through every channel that is on
mersu-meter alert off        # every channel off
```

`notification`, `popup` and `mark` take `on` or `off`; `command` takes a shell command or `''` to clear it; `repeat` takes minutes, `0` for once per window; `on` and `off` on their own turn every channel on or off, keeping `repeat`. The change is written at once and reaches the running app immediately, instead of waiting for its next refresh.

`alert test` asks the running app to send a test alert through the channels that are on, so the notification, the popup and the shell command all fire the way they do for a real alert. It exits `1` when Meter is not running, since the app owns the channels, and `2` when no channel is on. Settings can go in the same call: `mersu-meter alert popup on test`.

## Updates

`Info.plist` names the feed, `https://github.com/Barmore-Genc/mersu-meter/releases/latest/download/appcast.xml`, and the public half of an EdDSA key. Sparkle checks the feed once a day, and Settings has a **Check for Updates** button at the bottom for a check you asked for. Either way the app offers the update in a dialog and waits: nothing installs on its own.

Releases are built by the **Release** workflow (`.github/workflows/release.yml`) on GitHub Actions. Pushing a tag `vX.Y.Z` that matches `CFBundleShortVersionString` in `Resources/Info.plist` starts it, and a manual run can do a dry run that builds, signs and notarizes without publishing. The workflow creates a draft release, builds the app, signs everything Sparkle nests inside it with the Developer ID Application certificate, notarizes and staples the app and DMG, writes `dist/appcast.xml` signed with the Sparkle EdDSA key, uploads the DMG and appcast to the draft, attests build provenance, and then publishes the draft. The appcast is an asset of the release alongside the DMG, which is what makes `releases/latest/download/appcast.xml` point at the newest one.

The workflow runs in the GitHub `release` environment; none of its secrets are repository-wide. Set these in the environment (`gh secret set NAME --env release`):

| Secret | What it is |
| --- | --- |
| `CODESIGN_CERTIFICATE_BASE64` | Base64 of the Developer ID Application certificate and private key exported as a `.p12` |
| `CODESIGN_CERTIFICATE_PASSWORD` | Password for that `.p12` |
| `SPARKLE_PRIVATE_KEY_BASE64` | Base64 of the EdDSA private key exported with `generate_keys -x` below |
| `NOTARIZE_API_KEY_BASE64` + `NOTARIZE_API_KEY_ID` (+ optional `NOTARIZE_API_KEY_ISSUER`) | App Store Connect API key `.p8` and its key ID / issuer ID |
| `APPLE_ID` + `APP_SPECIFIC_PASSWORD` | Alternative notarization credentials when no API key is set |

The team ID `63QQLP356Q` is in the workflow. To publish, bump `CFBundleShortVersionString` and `CFBundleVersion` in `Resources/Info.plist`, commit, and push a matching tag:

```bash
git tag v1.2.0 && git push origin v1.2.0
```

To check a downloaded release's provenance:

```bash
gh attestation verify "Mersu-Meter-1.2.0.dmg" --repo Barmore-Genc/mersu-meter
```

`scripts/release.sh` can still build and notarize locally using the `mersu-notary` keychain profile in your login Keychain (pass `--publish` to upload a draft). The appcast is still signed with the same Sparkle key, which lives in your login Keychain under the account `dev.bgenc.mersu.meter`. Back it up and upload it to the release environment with

```bash
./Vendor/bin/generate_keys --account dev.bgenc.mersu.meter -x /tmp/key.txt
base64 < /tmp/key.txt | gh secret set SPARKLE_PRIVATE_KEY_BASE64 --env release
cat /tmp/key.txt | pbcopy && rm /tmp/key.txt
```

and restore it on another Mac with `-f`. A lost key means installed copies reject anything signed with a new one, and the only fix is a release with a rotated `SUPublicEDKey` that everyone installs by hand.

Copies without Sparkle, which is every release before 1.0.6, only find updates by installing once from the DMG. Sparkle takes over from there.

## When it reads

The meter reads on a timer that follows how much the numbers are moving. A window whose `used` changed in the last half hour means someone is working, so it reads every minute; otherwise every five. On battery both are stretched: every five minutes while the numbers move, every ten when they do not.

A Mac nobody has touched for ten minutes is read every quarter hour, and every half hour on battery. A locked or sleeping screen gets no reads at all, and the meter reads once when the screen comes back, since that is when the numbers have moved and can be seen.

The menu bar icon says which of the two is happening: `zzz` while nobody is at the Mac, a lock while the screen is off. Opening the panel or pressing refresh throws both flags away and reads them again from the system, so a notification that never arrived cannot leave the icon stuck.

`refreshSeconds` in `providers.json` is a floor on all of them, so a bigger number makes every case slower. Opening the panel or pressing refresh reads straight away whatever the timer says, and plugging in or unplugging changes the intervals without a relaunch.

A quiet meter therefore runs nothing between readings, and a meter in use is never more than a minute behind.

Every read in the log says which of these asked for it: `app start`, `settings changed`, `panel open`, `refresh button`, `after sign in`, `back at the Mac`, or `scheduled (active)`, `scheduled (idle)`, `scheduled (battery, active)`, `scheduled (battery, idle)`.

## Logs

Right-click the menu bar icon and choose Logs… for what the app did: where it found the Claude Code CLI, what a probe returned, the status of each request, and any Keychain or login item error. Every line is scrubbed before it is written, so a key or anything shaped like a token reads as `<redacted:…>`.

The file is `~/Library/Application Support/Mersu Meter/meter.log`, and rolls over to `meter.log.1` at 1 MB.

## Settings

`~/Library/Application Support/Mersu Meter/providers.json`:

```json
{
  "refreshSeconds": 60,
  "providers": [
    { "kind": "claude", "id": "claude", "name": "Claude" },
    { "kind": "openrouter", "id": "openrouter", "name": "OpenRouter" }
  ]
}
```

Kinds: `claude`, `synthetic`, `opencode`, `openrouter`, `command`.

### Menu bar

Settings → Menu bar lists every provider. The ones above the line show in the menu bar in that order, and the ones below it stay out. Drag a row, or use its up and down arrows, to reorder within either group; the X hides a shown provider and the + brings a hidden one back. The arrows and buttons carry VoiceOver labels, so none of it needs a mouse. Each reading starts with its provider's mark, like `[Claude] 45% / 12% · [OpenRouter] 30%`. A command provider has no mark of its own, so it falls back to its name. One provider always stays above the line.

### Alerts file

Settings → Alerts writes `~/Library/Application Support/Mersu Meter/alerts.json`, and the app reads it again on every refresh and whenever the CLI announces a change. Its keys are `notification`, `popup`, `menuBarMark`, `command` and `repeatMinutes`. A missing file, or a key missing from it, means the same as `false`, an empty command and a repeat of zero.

### Custom providers

`command` runs a shell command and maps JSON fields to windows. `scale` divides the value, so `100` turns a percentage into a fraction:

```json
{
  "kind": "command",
  "id": "acme",
  "name": "Acme",
  "command": "acme usage --json",
  "captured_at": "generated_at",
  "windows": [
    { "short": "5h", "label": "Session", "used": "limits.hour.used", "scale": 100, "resets_at": "limits.hour.resets_at", "period": 18000 },
    { "short": "wk", "label": "Week", "used": "limits.week.used", "scale": 100, "resets_at": "limits.week.resets_at", "period": 604800, "detail": "spend.label" }
  ]
}
```

`period` is the window length in seconds, which is what makes the pace calculation possible.
