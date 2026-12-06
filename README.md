# Meter

A menu bar app for subscription and API usage. It shows what is used and when it resets, and turns the text red when the current rate would run the allowance out before the reset.

Built for macOS 14 and later. Single Swift target, no dependencies.

## What it reads

| Provider | Source | Needs |
| --- | --- | --- |
| Claude | `~/Library/Application Support/Claude/plan-usage-history.json`, and Claude Code's status line | Claude.app signed in, or a Claude Code session started with Meter's settings file |
| Synthetic | `GET https://api.synthetic.new/v2/quotas` | API key |
| OpenCode Go | `GET https://opencode.ai/inference/go/v1/usage` (falls back to `/zen/go/v1/usage`) | API key |
| OpenRouter | `GET https://openrouter.ai/api/v1/key`, then `/api/v1/credits` when the key has no limit | API key |

Any other provider can be added with a shell command that prints JSON, see [Custom providers](#custom-providers).

### Claude

Two local sources, merged by freshness:

- **Claude.app's cache** holds `fh` (5 hour) and `sd` (week) percentages, the numbers the app itself shows. It is written every five minutes, only while Claude.app runs, and only when its plan usage tray has been opened in the last 24 hours. That last part is why the app shows a sample age: a cache that has not moved in a day is still a cache.
- **Claude Code's status line** carries `rate_limits.five_hour` and `rate_limits.seven_day` with exact `used_percentage` and `resets_at`, plus per-model weekly windows. Claude Code only sends it to a process it runs as its status line.

The status line is optional. Meter never writes into `~/.claude`. Instead it keeps a settings file of its own and you start Claude Code with it:

```bash
claude --settings "$HOME/Library/Application Support/Meter/claude-statusline.json"
```

Both the command and an alias for it are on the Claude section of Settings, with a copy button.

Read that way, nothing is installed into Claude Code, and quota requests cost nothing: the status line runs locally.

### API keys

Keys are stored in your own Keychain, under `dev.bgenc.meter`, one item per provider. They are used only for the read-only request in the table above. `providers.json` holds provider names and endpoints, never keys.

## Pace

For each window, Meter assumes the average rate since the window opened holds. It compares the time left before exhaustion with the time left before the reset. If the first is shorter, the numbers turn the warning color; otherwise they stay in the normal menu bar color. The first 30 minutes of a window are ignored, because an average over minutes says nothing.

`used` at or above 90% is warned about regardless of pace. The warning color is set in Settings → Appearance.

## Build

```bash
./scripts/build.sh          # builds build/Meter.app
open build/Meter.app
```

The bundle is ad-hoc signed, which is enough for login items and Keychain items on this machine.

## Settings

`~/Library/Application Support/Meter/providers.json`:

```json
{
  "refreshSeconds": 60,
  "providers": [
    { "kind": "claude", "id": "claude", "name": "Claude" },
    { "kind": "openrouter", "id": "openrouter", "name": "OpenRouter" }
  ]
}
```

Kinds: `claude`, `claude-desktop`, `claude-statusline`, `synthetic`, `opencode`, `openrouter`, `command`.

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
