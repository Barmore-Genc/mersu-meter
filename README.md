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

## Build

```bash
./scripts/build.sh          # builds build/Mersu Meter.app
open "build/Mersu Meter.app"
```

The bundle is ad-hoc signed, which is enough for login items and Keychain items on this machine. GitHub Actions builds the same way and verifies the bundle signature on every push to `main` and pull request (`.github/workflows/ci.yml`).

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

`--json` (or `--format json`) prints one object with `schema_version`, `generated_at` and `providers[]`. Each provider has `id`, `name`, `kind`, `ok`, `error`, `source`, `captured_at` and `windows[]`. Each window has `id`, `short`, `label`, `used`, `used_percent`, `remaining_percent`, `resets_at`, `resets_in_seconds`, `period_seconds`, `detail`, `needs_attention`, `pace` and, when the window is measured in money, `amount_spent`, `amount_limit`, `amount_remaining` and `currency`. A window with no cap has `uncapped: true` and null percentages, because there is no bar to draw.

Exit status is `0` when every requested provider answered, `1` when at least one could not be read (the JSON and text still include the others and the error), and `2` when the command line was not understood.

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
