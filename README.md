# qwen-pod-ops

Cloud-side automation for the Qwen-Image 2.1 comic pipeline on RunPod.

The workstation that drives OpenCode is not always on, so pod management moved
here. GitHub Actions runs every 30 minutes, independent of any local machine.

## What it does

| Step | Behaviour |
| :--- | :--- |
| `scripts/retry.sh` | Tries to create `qwen-comic-pod` (EU-RO-1, COMMUNITY, 1x RTX 4090, CUDA 13.2). `400 no capacity` exits quietly; an existing pod short-circuits the run; on success it waits for `RUNNING`, pushes `setup_comfyui.sh` into the pod and starts it detached. |
| `scripts/safety-net.sh` | Alerts once when the pod has been `RUNNING` for 6+ hours, since the idle auto-stop automation is paused during testing. Marker file `/workspace/.alert_sent` keeps it to one alert per pod. |

Both report to Telegram.

## Required secrets

| Secret | Source |
| :--- | :--- |
| `RUNPOD_API_KEY` | RunPod console → Settings → API Keys (Read & Write) |
| `TELEGRAM_BOT_TOKEN` | BotFather |
| `TELEGRAM_CHAT_ID` | Target chat id |

## Manual test

Actions → **pod-ops** → **Run workflow** → leave `dry_run` checked.

A dry run validates the API key against `GET /v2/catalog/gpus` and sends a
Telegram message. It never creates a pod and never costs money.

## Resource facts

- Pod: `qwen-comic-pod`, RTX 4090 community, $0.34/hr
- Volume: `gj3hldczru` (40 GB, EU-RO-1) mounted at `/workspace`, ~$0.0039/hr
- Template: `wgd3p4n4o6` (ComfyUI CUDA 13.0)
- Installer log inside the pod: `/workspace/setup_comfyui.log`

## Cadence

`*/30 * * * *`. GitHub cron is best-effort and can lag 5–15 minutes; that is
irrelevant for capacity hunting. Scheduled workflows are only auto-disabled
after 60 days of inactivity in **public** repositories, so keep this repo
private.
