# Ashen Arena — cloud training image, ENV ONLY.
# The game binary, BTR_2_1.py, checkpoints, and ONNX exports are NOT baked in here —
# they're supplied at runtime via a bind mount (local) / Network Volume (RunPod),
# both mounted at /workspace. Rebuild this image only when a pip dependency or a
# display/rendering dependency changes.

FROM nvcr.io/nvidia/pytorch:25.11-py3

ENV DEBIAN_FRONTEND=noninteractive

# Request graphics capability from the NVIDIA Container Toolkit, not just compute/utility —
# needed for GPU-accelerated Xorg rendering below. Still requires the container to actually be
# launched with GPU access (--gpus all locally; RunPod's own GPU attachment on the Pod) — this
# ENV alone only declares which capabilities to request once that access exists.
ENV NVIDIA_DRIVER_CAPABILITIES=all

RUN apt-get update && apt-get install -y --no-install-recommends \
    git wget libx11-6 libxext6 libxi6 libxrandr2 libxss1 \
    libxcursor1 libxinerama1 libgl1 libgtk-3-0 \
    xserver-xorg-core x11-utils mesa-utils xvfb \
    && rm -rf /var/lib/apt/lists/*

# Decided dependency list (cloud_plan.md item 4):
# - godot_rl, cleanrl kept as-is (cleanrl stays; godot_rl[CleanRL] would pull in
#   roughly the same deps anyway, not worth the risk of a different install path)
# - GPUtil + psutil added (BTR_2_1.py's TrainingMonitor imports both)
# - stable-baselines3 dropped, confirmed absent from the built image's pip list
# - huggingface-sb3 is NOT listed below but still installs — confirmed transitive dependency
#   of godot_rl itself (its Hugging Face Hub push/pull support), not worth fighting
# - onnxruntime-gpu kept (needed if export_onnx.py runs in this same container)
RUN pip install --no-cache-dir \
    godot_rl==0.8.2 \
    cleanrl \
    gymnasium==1.0.0 \
    tensorboard==2.19.0 \
    wandb==0.21.3 \
    onnxruntime-gpu==1.22.0 \
    GPUtil \
    psutil

WORKDIR /workspace

COPY bootstrap.sh /usr/local/bin/bootstrap.sh
RUN chmod +x /usr/local/bin/bootstrap.sh

EXPOSE 6006
ENTRYPOINT ["/usr/local/bin/bootstrap.sh"]
