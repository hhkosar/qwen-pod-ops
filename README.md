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
| Pod `RUNNING`, environment not started | pushes `train/setup_train.sh` and `train/train_lora.sh` inline, starts the first with `nohup`, sends the pod's SSH details |
| Pod `RUNNING`, environment running | prints `ALREADY`, does nothing |
| Pod `RUNNING`, log contains `=== hazir` | one Telegram "environment ready" message |
| Pod `EXITED` / `ERROR` | logs only, never creates a replacement |

The duplicate-start guard lives **inside the pod** (`/workspace/.setup_started`
holds the installer PID), so two overlapping runs cannot start it twice.

`scripts/safety-net.sh` keys on the pod's `createdAt`. It alerts once per pod
lifetime; the marker `/workspace/.alert_sent` lives on the network volume, so no
repository state is needed.

## Character LoRA training

`train/` holds the trainer for the comic's six characters. It runs on any
community GPU with 24 GB — Qwen-Image 2.1 is 6.6 B parameters, 6.75 GB at int8,
so a 4090 is comfortable and no offloading is needed.

The handover is deliberately manual, because the dataset is NSFW and must not
land on a third-party host:

1. `pod-retry` catches a GPU, verifies CUDA, ships the trainer and starts the
   environment install (ai-toolkit + 16 GB of weights).
2. Telegram sends **one** message: pod id, price, and the pod's **direct** SSH
   endpoint — the only one that carries scp. Nothing is sent before that, and
   nothing is sent for pods that were rejected.
3. You upload the dataset:
   `scp -P <port> -i ~/.ssh/id_ed25519_runpod lora-datasets.zip <user>@<host>:/workspace/`
4. Training is started from here over the exec endpoint, once the upload is done.
5. When the log says `=== hepsi bitti`, you pull `/workspace/lora/*/*.safetensors`
   with scp and stop the pod.

```bash
python3 train/build_dataset.py --zip      # 164 images, 29 MB, captions included
```

See [train/README.md](train/README.md) for the pod-side run, the settings that
matter, and the time and cost estimate (≈ 6 h, ≈ $2 for all six subjects).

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
- Environment log inside the pod: `/workspace/setup_train.log`

The CUDA filter is `13.0`–`13.4`: that is what the ComfyUI template image
accepts, and it lets the scheduler place the pod on any host in that range.

## How the hunt works

Capacity appears in windows of seconds, and GitHub's cron cannot fire faster
than once every 5 minutes, so `scripts/retry.sh` is a **loop**, not a single
attempt:

1. every `INTERVAL` (30 s) it tries RTX 4090, then RTX 5090, on community cloud,
   with no data centre pinned;
2. a created pod is checked over SSH with `nvidia-smi -L`. Community hosts hand
   out pods whose container never receives a usable GPU, which bill for nothing;
3. the check needs **three definite failures after the container has had
   `GPU_SETTLE` (90 s) to start**. During the first minute the driver is still
   loading and `NVIDIA_VISIBLE_DEVICES` still reads `void`, so a single early
   "no GPU" answer deleted healthy pods — 313 of them in one afternoon;
4. a pod that fails the check is **deleted** and the hunt continues;
5. the first pod that passes gets the installer and the hunt stops.

A pod stuck before `RUNNING` for `STARTUP_GRACE` (900 s) is deleted too, so it
cannot block the name forever.

Two things learned the hard way:

- **No global volume at creation.** Hosts answer
  `failed to mount volumes: not available on this machine` and the container
  never starts. Models therefore live on the container disk and are lost when
  the pod is terminated.
- **exec is unreliable.** On a running container it can answer 409 "container
  is starting" for ten minutes, so the GPU probe uses SSH (`SSH_KEY` secret) and
  falls back to exec only when no key is present.

## Cadence and quota

One run loops for `MAX_RUNTIME` (default 5h30m) and the cron restarts it every
6 hours. That is ~330 billed minutes per run, so a private repository's 2000
free minutes cover only about 6 runs a month. For true 24/7 hunting either make
the repo public (unlimited minutes) or run the same script locally while the
workstation is on:

```bash
MAX_RUNTIME=28800 INTERVAL=30 bash scripts/retry.sh
```

Never run both at once: two hunters will create two pods.
