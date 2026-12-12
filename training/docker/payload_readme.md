# Ashen Arena — Cloud Training Payload

> What lives on the training payload (local bind mount / RunPod Network Volume) and why.
> For the full picture see `cloud_plan.md` and `phase1_execution_guide.md`.

## What you upload here manually
- `Ashen_Arena.x86_64` — Linux export of the game (single file, embed_pck=true). Re-upload
  whenever the game changes; the Docker image doesn't contain this.
- `BTR_2_1.py` — the trainer. Re-upload whenever training logic/hyperparameters change.
- `run_training.sh` — launch logic (env-var defaults, display setup, logging, RunPod cleanup).
  Re-upload whenever launch behavior changes. The Docker image only contains a tiny bootstrap
  script that hands off to this file — that's why it lives here, not baked into the image.
- `export_onnx.py` — optional, standalone checkpoint-to-ONNX exporter. Rarely changes.

None of the above need a Docker rebuild/push to update — just overwrite the file here.

## What gets written here automatically (nothing to set up)
- `checkpoint.pth` — resumable training state, saved periodically (every 250k steps) and on
  crash/interrupt. Pass its path as `CHECKPOINT=` to resume a run.
- `policy_latest.onnx` — latest policy in ONNX form, same save cadence as the checkpoint.
- `wandb/` — local wandb run records.
- `logs/run_<timestamp>.log` — full console output of each run (Python and, if it inherits the
  same output stream, Godot too).
- A `BTR_AshenArena.../`-style run folder per training run.

## What deliberately does NOT go here
- `WANDB_API_KEY` — passed as an environment variable at launch, never stored as a file.
- Python/pip dependencies — these live in the Docker image, not here.

## Format
Same structure locally (`~/ashen_cloud_test/payload/`, bind-mounted) and on RunPod (a
Network Volume, mounted at `/workspace`) — identical role, different plumbing underneath.
