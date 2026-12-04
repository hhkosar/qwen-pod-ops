# qwen-pod-ops

Cloud-side automation for the Qwen-Image 2.1 comic pipeline on RunPod.

The workstation that drives OpenCode is not always on, so pod management moved
here. GitHub Actions runs independent of any local machine.

## Two workflows, one active at a time

| Workflow | When it runs | Job |
| :--- | :--- | :--- |
| `pod-retry` | only while **no pod exists** | Try to create `qwen-comic-pod`; on success start the installer |
| `safety-net` | only while a **pod exists** | Warn once after 6 hours of billing |

Handover is explicit: `pod-retry` enables `safety-net` and disables itself the
moment a pod exists. `safety-net` does the reverse when the pod disappears. So
the search really stops once a pod is up — no further API calls, no billed
minutes, and no way to create a second pod.

If a handover fails, the run turns red (the pod-created Telegram message still
arrives). Recover with:

```bash
gh workflow enable pod-retry.yml
gh workflow disable safety-net.yml
```

## Behaviour details

`scripts/retry.sh`

| State | Result |
| :--- | :--- |
| No pod, capacity missing (`400`) | exits 0 quietly, next run tries again |
| No pod, queued (`202`) | Telegram note, a later run finds the pod by name |
| Pod `RUNNING`, installer not started | pushes `setup_comfyui.sh` inline, starts it with `nohup` |
| Pod `RUNNING`, installer running | prints `ALREADY`, does nothing |
| Pod `RUNNING`, log contains `=== bitti` | one Telegram "setup complete" message |
| Pod `EXITED` / `ERROR` | logs only, never creates a replacement |

The duplicate-start guard lives **inside the pod** (`/workspace/.setup_started`
holds the installer PID), so two overlapping runs cannot start it twice.

`scripts/safety-net.sh` keys on the pod's `createdAt`. It alerts once per pod
lifetime; the marker `/workspace/.alert_sent` lives on the network volume, so no
repository state is needed.

## Required secrets

| Secret | Source |
| :--- | :--- |
| `RUNPOD_API_KEY` | RunPod console → Settings → API Keys (Read & Write) |
| `TELEGRAM_BOT_TOKEN` | BotFather |
| `TELEGRAM_CHAT_ID` | Target chat id |

`GITHUB_TOKEN` is provided automatically and only needs `actions: write` for the
schedule handover.

## Manual test

Actions → **pod-retry** → **Run workflow** → leave `dry_run` checked.

A dry run validates the API key against `GET /v2/catalog/gpus` and sends a
Telegram message. It never creates a pod and never costs money.

## Resource facts

- Pod: `qwen-comic-pod`, RTX 4090 24 GB, EU-RO-1 community, $0.34/hr
- Volume: `gj3hldczru` (40 GB, EU-RO-1) mounted at `/workspace`, ~$0.0039/hr
- Template: `wgd3p4n4o6` (ComfyUI CUDA 13.0)
- Installer log inside the pod: `/workspace/setup_comfyui.log`

The CUDA filter must be `13.0`. EU-RO-1 community 4090 hosts report
`12.2, 12.8, 13.0`; asking for `13.2` makes the scheduler answer "no longer any
instances available with the requested specifications" even though the catalog
shows stock. The template image is CUDA 13.0, so 13.0 is also the correct
match for it.

## Cadence and quota

`*/30 * * * *` on both workflows, but only one job actually runs each slot.
GitHub bills a minimum of one minute per job, so budget ~1440 minutes/month
against the 2000-minute private repo allowance. Do not add more frequent crons.

GitHub cron is best-effort and can lag 5–15 minutes; that is irrelevant for
capacity hunting. Scheduled workflows are only auto-disabled after 60 days of
inactivity in **public** repositories, so keep this repo private.
