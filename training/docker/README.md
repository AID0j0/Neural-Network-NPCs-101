# Docker (Phase 1, local)

Structure (owner preference 2026/09/16: simple, executables live in training/ directly - no
separate payload folder): **training/ itself is the payload.** The container bind-mounts the
whole training/ folder as /workspace, so the game binary, BTR_2_1.py, export_onnx.py, run dirs
and wandb/ all stay exactly where the native Windows runs put them.

## One-time
1. Docker Desktop installed + running (WSL2 backend) - owner, admin install.
2. GPU check: `docker run --rm --gpus all nvidia/cuda:12.6.0-base-ubuntu24.04 nvidia-smi`

## Build the image (only when pip deps change)
```bash
cd /c/skool_courses/2_1/RPG_AI_Arena/training
docker build -f docker/Dockerfile -t ashen-arena-env:latest docker/
```

## Run (smoke: FRAMES small; real run: omit FRAMES for the 2B default)
```bash
docker run --rm --gpus all \
  -e WANDB_API_KEY=<key> \
  -e FRAMES=2000000 \
  -v "C:\skool_courses\2_1\RPG_AI_Arena\training:/workspace" \
  ashen-arena-env:latest
```
The script expects `Ashen_Arena.x86_64` (+ matching `.pck`) in training/ - the Linux export.
Everything else (checkpoint.pth, policy_latest.onnx, run dirs) lands in training/, same as
native runs. File permissions inside the container run as root: files the container writes are
owned by root - on Windows bind mounts this is usually transparent, watch for it if something
refuses to overwrite.

Note: GPU usage inside WSL2 Docker shares the machine with Windows - for the speed comparison
(phase 1 step 4) run the native and docker tests back to back, machine otherwise idle.
