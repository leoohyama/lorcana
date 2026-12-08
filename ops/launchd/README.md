# Nightly workflow timer (launchd)

GitHub's `schedule:` trigger was creating our nightly runs 8–18 hours late.
Instead, a launchd timer on the runner Mac calls GitHub's `workflow_dispatch`
API at 2:00 AM local (Eastern) time, so runs start within seconds. The workflows no longer
have `schedule:` blocks; they are started only by this timer, by
`workflow_run` chaining, or by hand ("Run workflow" button).

Started by the timer: `pull_prices.yml`, `ebay_download.yml`, `update_metrics.yml`
nightly, plus `weekly_training.yml` when it's Sunday in UTC. Everything else
chains off those via `workflow_run`.

## Token

Create a fine-grained personal access token (GitHub → Settings → Developer
settings → Fine-grained tokens): repository access = only this repo,
permission **Actions: Read and write**. Add it to `~/.Renviron`:

```
GH_DISPATCH_TOKEN=github_pat_...
```

Check it without starting anything:

```
~/.local/bin/lorcana-dispatch.sh --check
```

## Install / update

```
mkdir -p ~/.local/bin
cp ops/launchd/lorcana-dispatch.sh ~/.local/bin/ && chmod +x ~/.local/bin/lorcana-dispatch.sh
cp ops/launchd/com.lorcana.dispatch.plist ~/Library/LaunchAgents/
launchctl bootout gui/$(id -u)/com.lorcana.dispatch 2>/dev/null
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.lorcana.dispatch.plist
```

The script is copied out of `~/Documents` because launchd jobs can't read
that folder without extra macOS privacy permissions.

## Operate

- Log: `~/Library/Logs/lorcana-dispatch.log`
- Fire now (really starts the pipeline): `launchctl kickstart gui/$(id -u)/com.lorcana.dispatch`
- Uninstall: `launchctl bootout gui/$(id -u)/com.lorcana.dispatch && rm ~/Library/LaunchAgents/com.lorcana.dispatch.plist`

If the Mac is asleep at 2:00 AM, launchd runs the job once when it wakes. If it's
powered off, that night is skipped.
