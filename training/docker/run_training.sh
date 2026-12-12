#!/bin/bash
set -e

# --- Crash diagnostics (added after two unexplained SIGSEGV crashes, Oct 2026) ---
# On a fatal signal (SIGSEGV, SIGABRT, ...) Python prints the traceback of EVERY thread to stderr,
# which the tee below saves into the run log. Silent during normal operation.
export PYTHONFAULTHANDLER=1
# NVIDIA's UCX library installs its own SIGSEGV handler that prints C-level frames only and hides
# the Python ones. "none" keeps it out of the way so faulthandler gets to report.
export UCX_HANDLE_ERRORS=none
# No core dumps: a core of this process is tens of GB and would be written onto the Network Volume.
ulimit -c 0

echo "=== ASHEN ARENA — CLOUD TRAINING IMAGE ==="
echo "Python: $(python --version 2>&1)"
echo "CUDA available: $(python -c 'import torch; print(torch.cuda.is_available())')"
echo "GPU count: $(python -c 'import torch; print(torch.cuda.device_count())')"
# Host fingerprint, so every run log identifies the machine class it ran on (crash-vs-host comparisons)
echo "Host: $(nvidia-smi --query-gpu=name,driver_version,memory.total --format=csv,noheader 2>/dev/null | head -1) | $(nvidia-smi 2>/dev/null | grep -o 'CUDA Version: [0-9.]*' | head -1) | CPU: $(lscpu 2>/dev/null | awk -F: '/Model name/{gsub(/^ +/,"",$2); print $2}') | threads: $(nproc --all 2>/dev/null) | RAM: $(free -g 2>/dev/null | awk '/Mem:/{print $2}')GB"
echo ""

export DISPLAY=:99

# --- Display setup: GPU-accelerated Xorg, falling back to Xvfb if that fails ---
# Xvfb only ever does software (CPU) rendering, by design — see cloud_plan.md. Xorg, backed by
# the real NVIDIA driver, renders on GPU instead — but this depends on the container actually
# having graphics capability (NVIDIA_DRIVER_CAPABILITIES=all, set in the Dockerfile) and hasn't
# been validated outside a RunPod smoke test yet. Falls back to the known-working Xvfb
# automatically if anything about the Xorg attempt fails, rather than blocking training entirely.
start_xorg() {
    echo "Attempting GPU-accelerated Xorg..."
    nvidia-xconfig --preserve-busid --enable-all-gpus -a --virtual=1280x720 --use-display-device=none \
        > /tmp/nvidia-xconfig.log 2>&1
    Xorg :99 -config /etc/X11/xorg.conf -noreset > /tmp/xorg.log 2>&1 &
    XORG_PID=$!
    sleep 5
    if kill -0 "$XORG_PID" 2>/dev/null && xdpyinfo -display :99 >/dev/null 2>&1; then
        echo "Xorg running on :99."
        if command -v glxinfo >/dev/null 2>&1; then
            RENDERER=$(glxinfo 2>/dev/null | grep "OpenGL renderer" || echo "  (glxinfo check failed)")
            echo "Renderer check: $RENDERER"
            case "$RENDERER" in
                *llvmpipe*|*softpipe*|*"failed"*)
                    echo "WARNING: Xorg started but is rendering in software, not on GPU — same slowdown as Xvfb, just via a different X server." ;;
            esac
        fi
        return 0
    else
        echo "Xorg failed to start — see /tmp/xorg.log and /tmp/nvidia-xconfig.log for details."
        return 1
    fi
}

start_xvfb() {
    echo "Using Xvfb (software rendering — reliable, but slower)."
    Xvfb :99 -screen 0 1280x720x24 > /tmp/xvfb.log 2>&1 &
    sleep 3
}

if command -v nvidia-xconfig >/dev/null 2>&1 && command -v Xorg >/dev/null 2>&1; then
    start_xorg || start_xvfb
else
    echo "Xorg/nvidia-xconfig not available in this image — using Xvfb."
    start_xvfb
fi
echo ""

# Everything below lives on the mounted volume (bind mount locally, Network Volume on
# RunPod): the game binary, BTR_2_1.py, and where checkpoints/ONNX exports get written.
WORKSPACE="${WORKSPACE:-/workspace}"
cd "$WORKSPACE"

# --- Defaults + environment variable overrides ---
# Matches the confirmed local invocation (flows.md):
#   python BTR_2_1.py --env_path=<exe> --num_envs=4 --track=false
# NOTE: cloud runs should use TRACK=true — checkpoint.pth (the resumable one) is only
# written when --track=true (see cloud_plan.md §4).
ENV_PATH="${ENV_PATH:-$WORKSPACE/Ashen_Arena.x86_64}"   # confirm actual filename after export

# A file bind-mounted in from a Windows folder does not carry a Linux executable bit,
# so this must happen every container start, not just once at build time (that's why
# the old image's build-time `RUN chmod +x` doesn't work anymore now that the binary
# lives on the mount instead of being COPY'd in).
if [ -f "$ENV_PATH" ]; then
    chmod +x "$ENV_PATH"
else
    echo "WARNING: ENV_PATH ($ENV_PATH) not found yet — check the mount and the filename."
fi

NUM_ENVS="${NUM_ENVS:-4}"
FRAMES="${FRAMES:-2000000000}"
TRACK="${TRACK:-true}"
WANDB_PROJECT_NAME="${WANDB_PROJECT_NAME:-AshenArena_t1}"
CHECKPOINT="${CHECKPOINT:-}"       # path to checkpoint.pth to resume from, blank = fresh run
DEVICE="${DEVICE:-}"               # blank = auto-detect (cuda if available, else cpu)
SEED="${SEED:-1}"
EXTRA_ARGS="${EXTRA_ARGS:-}"       # any other BTR_2_1.py flag not covered above, e.g. "--bs 512 --lr 5e-5"

# Crash/hang handling (none of these change training itself):
KEEP_ALIVE_ON_CRASH_MIN="${KEEP_ALIVE_ON_CRASH_MIN:-0}"  # >0: after a CRASH keep the pod up this many minutes before removing it (billing continues meanwhile). 0 = remove immediately.
HANG_TIMEOUT_MIN="${HANG_TIMEOUT_MIN:-30}"               # >0: if the run log gets no new output for this long, SIGABRT the trainer so every thread's stack is dumped. 0 = off.
HEARTBEAT_SEC="${HEARTBEAT_SEC:-120}"                    # how often the diagnostics sidecar file gets a line
HANG_TIMEOUT_SEC="${HANG_TIMEOUT_SEC:-$(( HANG_TIMEOUT_MIN * 60 ))}"
WATCHDOG_GRACE_SEC="${WATCHDOG_GRACE_SEC:-600}"          # watchdog ignores the first minutes (Godot start-up)
WATCHDOG_POLL_SEC="${WATCHDOG_POLL_SEC:-60}"

echo "Training with:"
echo "  ENV_PATH           = $ENV_PATH"
echo "  NUM_ENVS            = $NUM_ENVS"
echo "  FRAMES              = $FRAMES"
echo "  TRACK               = $TRACK"
echo "  WANDB_PROJECT_NAME  = $WANDB_PROJECT_NAME"
echo "  CHECKPOINT          = ${CHECKPOINT:-<none, fresh run>}"
echo "  DEVICE              = ${DEVICE:-<auto>}"
echo "  SEED                = $SEED"
echo "  EXTRA_ARGS          = $EXTRA_ARGS"
echo "  HANG_TIMEOUT_MIN    = $HANG_TIMEOUT_MIN (0 = watchdog off)"
echo "  KEEP_ALIVE_ON_CRASH_MIN = $KEEP_ALIVE_ON_CRASH_MIN (0 = remove pod immediately)"
echo ""

CMD="python BTR_2_1.py --env_path \"$ENV_PATH\" --num_envs \"$NUM_ENVS\" --frames \"$FRAMES\" --track \"$TRACK\" --wandb_project_name \"$WANDB_PROJECT_NAME\" --seed \"$SEED\""
[ -n "$CHECKPOINT" ] && CMD="$CMD --checkpoint \"$CHECKPOINT\""
[ -n "$DEVICE" ]     && CMD="$CMD --device \"$DEVICE\""
[ -n "$EXTRA_ARGS" ] && CMD="$CMD $EXTRA_ARGS"

# Capture everything the whole process tree prints — Python's own output AND, if the Godot
# subprocess inherits the same stdout/stderr (the common default), its console prints too —
# into a timestamped file on the mounted volume, so it survives the container and can be
# downloaded mid-run from RunPod without a live terminal attached.
mkdir -p "$WORKSPACE/logs" "$WORKSPACE/diag"
RUN_STAMP="$(date +%Y%m%d_%H%M%S)"
LOG_FILE="$WORKSPACE/logs/run_${RUN_STAMP}.log"
# Sidecar with one timestamped health line every HEARTBEAT_SEC (own folder, so logs/ still holds
# exactly one file per run). Tells you WHEN a run went quiet/died and what the process looked like.
HB_FILE="$WORKSPACE/diag/run_${RUN_STAMP}.heartbeat.log"
PID_FILE="/tmp/btr_train.pid"
echo "Running: $CMD"
echo "Full console output also being saved to: $LOG_FILE"
echo "Heartbeat sidecar: $HB_FILE"
echo ""

train_pid() { cat "$PID_FILE" 2>/dev/null; }

describe_exit() {
    case "$1" in
        0)   echo "clean exit" ;;
        130) echo "SIGINT - interrupted" ;;
        134) echo "SIGABRT - watchdog hang-kill, or a native library abort()" ;;
        137) echo "SIGKILL - usually the kernel/cgroup out-of-memory killer, or an external kill" ;;
        139) echo "SIGSEGV - segmentation fault" ;;
        143) echo "SIGTERM - stopped from outside, e.g. pod stop" ;;
        *)   echo "exit code $1" ;;
    esac
}

heartbeat() {
    set +e   # a vanished process between two reads must not end this loop
    while sleep "$HEARTBEAT_SEC"; do
        PID="$(train_pid)"
        [ -n "$PID" ] && [ -d "/proc/$PID" ] || continue
        STATE=$(awk '/^State:/{print $2}' "/proc/$PID/status" 2>/dev/null)
        THREADS=$(awk '/^Threads:/{print $2}' "/proc/$PID/status" 2>/dev/null)
        RSS_MB=$(awk '/^VmRSS:/{printf "%d", $2/1024}' "/proc/$PID/status" 2>/dev/null)
        CPU_TICKS=$(awk '{print $14+$15}' "/proc/$PID/stat" 2>/dev/null)
        GPU=$(nvidia-smi --query-gpu=utilization.gpu,memory.used --format=csv,noheader,nounits 2>/dev/null | head -1 | tr -d ' ')
        CG=$(cat /sys/fs/cgroup/memory.current 2>/dev/null || cat /sys/fs/cgroup/memory/memory.usage_in_bytes 2>/dev/null)
        CG_MB=$(( ${CG:-0} / 1048576 ))
        FREE_MB=$(df -Pm "$WORKSPACE" 2>/dev/null | awk 'NR==2{print $4}')
        LOG_AGE=$(( $(date +%s) - $(stat -c %Y "$LOG_FILE" 2>/dev/null || date +%s) ))
        echo "$(date '+%F %T') pid=$PID state=${STATE:-?} threads=${THREADS:-?} rss_mb=${RSS_MB:-?} cpu_ticks=${CPU_TICKS:-?} gpu_util%,mem_mb=${GPU:-?} container_mem_mb=$CG_MB volume_free_mb=${FREE_MB:-?} log_age_s=$LOG_AGE" >> "$HB_FILE"
    done
}

# Hang watchdog: a run that stops printing for HANG_TIMEOUT_SEC gets SIGABRT. With
# PYTHONFAULTHANDLER=1 that makes Python dump every thread's stack into the run log, then the
# normal cleanup below runs. It never restarts anything - no resume, no replay-buffer reset.
watchdog() {
    set +e
    [ "$HANG_TIMEOUT_SEC" -gt 0 ] || return 0
    sleep "$WATCHDOG_GRACE_SEC"
    while sleep "$WATCHDOG_POLL_SEC"; do
        PID="$(train_pid)"
        [ -n "$PID" ] && [ -d "/proc/$PID" ] || return 0
        AGE=$(( $(date +%s) - $(stat -c %Y "$LOG_FILE" 2>/dev/null || date +%s) ))
        if [ "$AGE" -gt "$HANG_TIMEOUT_SEC" ]; then
            MSG="[WATCHDOG] $(date '+%F %T') no output for ${AGE}s (limit ${HANG_TIMEOUT_SEC}s) - sending SIGABRT to pid $PID so faulthandler dumps every thread's stack"
            echo "$MSG" >> "$HB_FILE"
            echo "$MSG" >> "$LOG_FILE"
            echo "$MSG"
            kill -ABRT "$PID"
            return 0
        fi
    done
}

rm -f "$PID_FILE"
heartbeat &
HB_PID=$!
watchdog &
WD_PID=$!

# Temporarily disable exit-on-error just for the training command: a crash here should still
# fall through to the cleanup/auto-stop logic below (so a crashed RunPod pod doesn't keep
# billing while idle), not abort the script immediately the way `set -e` normally would.
# The inner `echo $BASHPID` records the trainer's PID (exec keeps it) for the heartbeat/watchdog.
set +e
eval "echo \$BASHPID > \"$PID_FILE\"; exec $CMD" 2>&1 | tee -a "$LOG_FILE"
TRAIN_EXIT_CODE=${PIPESTATUS[0]}
set -e
kill "$HB_PID" "$WD_PID" 2>/dev/null || true

if [ "$TRAIN_EXIT_CODE" -eq 0 ]; then
    echo "Training finished successfully."
else
    echo "Training exited with code $TRAIN_EXIT_CODE ($(describe_exit "$TRAIN_EXIT_CODE")) — log saved regardless, at $LOG_FILE."
    {
        echo ""
        echo "=== CRASH DIAGNOSTICS $(date '+%F %T') ==="
        echo "exit: $TRAIN_EXIT_CODE ($(describe_exit "$TRAIN_EXIT_CODE"))"
        echo "--- cgroup memory events (oom_kill > 0 = the kernel killed something for memory) ---"
        cat /sys/fs/cgroup/memory.events 2>/dev/null || cat /sys/fs/cgroup/memory/memory.oom_control 2>/dev/null || echo "(not readable)"
        echo "--- nvidia-smi ---"
        nvidia-smi 2>&1 | head -20
        echo "--- volume space ---"
        df -h "$WORKSPACE" 2>&1
        echo "--- last heartbeats ---"
        tail -5 "$HB_FILE" 2>/dev/null || echo "(none)"
    } 2>&1 | tee -a "$LOG_FILE" || true

    # Opt-in: keep a crashed pod alive for inspection (not for interrupts/stops).
    if [ "$KEEP_ALIVE_ON_CRASH_MIN" -gt 0 ] && [ "$TRAIN_EXIT_CODE" -ne 130 ] && [ "$TRAIN_EXIT_CODE" -ne 143 ]; then
        echo "KEEP_ALIVE_ON_CRASH_MIN=$KEEP_ALIVE_ON_CRASH_MIN: leaving the pod up for ${KEEP_ALIVE_ON_CRASH_MIN} min so you can inspect it, then removing it. Billing continues meanwhile."
        sleep $(( KEEP_ALIVE_ON_CRASH_MIN * 60 ))
    fi
fi

if [ -n "$RUNPOD_POD_ID" ]; then
    echo "RunPod detected (pod id: $RUNPOD_POD_ID). Removing pod to stop all billing (compute AND its own storage — the Network Volume holding your actual data is untouched, it's separate from the Pod)..."
    runpodctl remove pod "$RUNPOD_POD_ID"
else
    echo "Local run detected. Not stopping anything."
fi
