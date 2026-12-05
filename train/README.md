# Character LoRA training — Qwen-Image 2.1

Trains one character LoRA per folder with [ai-toolkit](https://github.com/ostris/ai-toolkit)
on a single RunPod community GPU. **24 GB is enough** — see the size note below.

```
train/
  build_dataset.py   local: normalise the character folders, write captions, zip
  train_lora.sh      pod:  install ai-toolkit, train, leave the LoRAs in /workspace/lora
  out/               generated dataset (git-ignored)
```

## Size note — 24 GB is not tight

Qwen-Image 2.1 is **6.6 B parameters**, not the 20 B of Qwen-Image 1.0. The
Comfy-Org repack ships an int8 checkpoint at **6.75 GB**, the Qwen3-VL-8B text
encoder at 8.7 GB int8, and the VAE at 0.62 GB. ai-toolkit unloads the text
encoder as soon as the captions are cached, so during the training loop only
the 6.75 GB DiT plus activations are resident.

A 24 GB card therefore runs 1024×1024, batch 1, gradient checkpointing, no
offloading. `train_lora.sh` still scales down below 20 GB.

## Dataset

`build_dataset.py` reads the hand-built folders and writes ai-toolkit's layout:
a flat folder per subject with `image.jpg` + `image.txt`.

| Subject | Images | Trigger |
| :--- | ---: | :--- |
| ece | 43 | `ohwx_ece` |
| ali_bey | 33 | `ohwx_ali` |
| sinan | 30 | `ohwx_sinan` |
| ahmet_bey | 20 | `ohwx_ahmet` |
| asli | 19 | `ohwx_asli` |
| burak | 19 | `ohwx_burak` |

164 images, 29 MB zipped. The source folders carry no captions, so every image
gets `trigger, a man` / `trigger, a woman`. Identity lives in the trigger; the
descriptor only keeps clothes and framing from binding to it. Adding real
per-image captions later improves likeness and pose control — drop a `.txt`
with the same stem next to the image and it is used untouched.

Two source images are skipped (one 194 px crop and one tiny duplicate) because
they are below `MIN_SIDE`.

```bash
python3 train/build_dataset.py --zip      # -> train/out/dataset, train/out/dataset.zip
```

## Run on a pod

`setup_train.sh` runs by itself when the hunter catches a GPU. It installs
ai-toolkit and prefetches the weights, then writes `=== hazir` and stops —
training is not started automatically, because the dataset is uploaded by hand.

```bash
# 1. from the workstation, once the pod is up (SSH details come in Telegram)
scp -P <port> -i ~/.ssh/id_ed25519_runpod train/out/dataset.zip root@<host>:/workspace/
ssh -p <port> -i ~/.ssh/id_ed25519_runpod root@<host> \
  'cd /workspace && rm -rf dataset && unzip -q dataset.zip -d dataset && ls dataset'

# 2. training, started from here over the exec endpoint
nohup bash /workspace/train_lora.sh > /workspace/train.log 2>&1 &

# 3. watch it
tail -f /workspace/train.log
```

`train_lora.sh` accepts a subject name to train just one (`train_lora.sh ece`).
Progress markers in the log: `=== bitti <subject>` per finished subject,
`=== hepsi bitti` at the end.

The zip unpacks to `dataset/<subject>/<image>.jpg` + `.txt`, which is the layout
`train_lora.sh` expects. `rm -rf dataset` first, so a re-upload replaces rather
than merges.

When it is done:

```bash
scp -P <port> -i ~/.ssh/id_ed25519_runpod \
  'root@<host>:/workspace/lora/*/*.safetensors' ./loras/
```

## What it downloads

| File | Size |
| :--- | ---: |
| `Comfy-Org/Qwen-Image-2.1` · `qwen_image_2.1_int8_convrot` | 6.75 GB |
| `Comfy-Org/Qwen-Image-2.1` · `qwen3vl_8b_int8_convrot` | 8.70 GB |
| `Comfy-Org/Qwen-Image-2.1` · `qwen_image_2.1_vae_bf16` | 0.62 GB |

≈ 16 GB, well inside the 50 GB container disk. Configs and the processor come
from `Qwen/Qwen-Image-2.1`.

## Settings that matter

| Key | Value | Why |
| :--- | :--- | :--- |
| `qtype` / `qtype_te` | `convrot8` | attaches the shipped int8 file as-is, no re-quantise pass |
| `cache_text_embeddings` | `true` | frees the 8.7 GB text encoder before training starts |
| `gradient_checkpointing` | `true` | trades ~30 % speed for several GB |
| `resolution` | `[512, 768, 1024]` | the model likes mixed buckets |
| `network.linear` | `16` | 20–43 images per subject; 32 overfits faster |
| `steps` | `1600` | ~35 passes over the smallest set, ~80 over the largest |
| `gradient_accumulation` | `2` | effective batch 2 at batch_size 1 |

Estimated wall clock on a 4090: ~50–70 min per subject, ≈ 6 h for all six,
≈ **$2** at $0.34/hr. The 5090 is ~1.6× faster at twice the price.

## Using the result

`/workspace/lora/qwen21_<subject>/qwen21_<subject>.safetensors` — a normal
ComfyUI LoRA. Copy it into `ComfyUI/models/loras/` and prompt with the trigger
word. Rank 16, bf16, so it also works with the Q4_K_M GGUF turbo checkpoint at
inference.

The LoRA is trained on the **base** checkpoint, not the turbo one. At inference
with turbo it still works, but expect to run at CFG 1–2 and to lose a little
likeness; the base checkpoint with 20–30 steps reproduces the training
distribution most faithfully.
