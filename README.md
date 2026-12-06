# Meter

A menu bar app for subscription and API usage. It shows what is used and when it resets, and turns the text red when the current rate would run the allowance out before the reset.

Built for macOS 14 and later. Single Swift target, no dependencies.

## What it reads

| Provider | Source | Needs |
| --- | --- | --- |
| Claude | Claude Code's status line | Claude Code signed in, started with Meter's settings file |
| Synthetic | `GET https://api.synthetic.new/v2/quotas` | API key |
| OpenCode Go | `GET https://opencode.ai/inference/go/v1/usage` (falls back to `/zen/go/v1/usage`) | API key |
| OpenRouter | `GET https://openrouter.ai/api/v1/key`, then `/api/v1/credits` when the key has no limit | API key |

Any other provider can be added with a shell command that prints JSON, see [Custom providers](#custom-providers).

### Claude

Claude Code sends plan usage to whatever it runs as its status line, and that is the only source Meter reads: `rate_limits.five_hour` and `rate_limits.seven_day` with `used_percentage` and `resets_at`, plus the per-model weekly windows. Nothing is read from Claude.app's own cache, and nothing is read from Claude Code's credentials.

Meter writes a settings file of its own at `~/Library/Application Support/Mersu Meter/claude-statusline.json`. Start Claude Code with it and usage arrives from then on:

```bash
claude --settings "$HOME/Library/Application Support/Mersu Meter/claude-statusline.json"
```

That costs no tokens, runs locally, and leaves `~/.claude` untouched. Claude Code needs its own sign-in for this (`claude auth login`), separate from Claude.app.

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

Kinds: `claude`, `synthetic`, `opencode`, `openrouter`, `command`.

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
