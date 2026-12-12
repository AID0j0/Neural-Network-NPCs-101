#!/bin/bash
# Tiny, rarely-changing entrypoint baked into the image. The real training-launch logic
# lives in run_training.sh on the mounted volume (bind mount locally, Network Volume on
# RunPod) so it can be edited/swapped without ever rebuilding or re-pushing this image.
set -e

WORKSPACE="${WORKSPACE:-/workspace}"
RUN_SCRIPT="$WORKSPACE/run_training.sh"

if [ ! -f "$RUN_SCRIPT" ]; then
    echo "ERROR: $RUN_SCRIPT not found on the mounted volume."
    echo "Upload run_training.sh to the payload/volume alongside BTR_2_1.py and the game binary."
    exit 1
fi

# Same reasoning as the game binary: a file uploaded from Windows doesn't carry Linux's
# executable bit, so this has to happen at every container start, not just once.
chmod +x "$RUN_SCRIPT"

# exec (not a plain call) replaces this process with run_training.sh rather than running it
# as a child process — matters because it means signals (like RunPod stopping the Pod) reach
# the actual training script directly, preserving the interrupt-save behavior already
# confirmed working (checkpoint.pth + ONNX saving correctly when a run gets interrupted).
exec "$RUN_SCRIPT"
