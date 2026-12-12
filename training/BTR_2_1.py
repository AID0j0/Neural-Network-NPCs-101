from __future__ import annotations
# Adapted for Ashen Arena multi-agent game RL training
import time
import argparse
import json
import multiprocessing as mp
import os
import random
from pathlib import Path
import torch
import torch as T
import torch.nn.functional as F
import torch.optim as optim
import numpy as np
from copy import deepcopy
from functools import partial
from torch import nn as nn, Tensor
from torch.nn import init
from math import sqrt
import math
# import matplotlib.pyplot as plt # i ditched this because on low hardware it can cause issues and wandb is better anyway
# from DolphinEnv import DolphinEnv

from godot_rl.wrappers.clean_rl_wrapper import CleanRLGodotEnv
import GPUtil
import psutil
import sys
import signal
from collections import deque

# cp1252-proof the console (module level on purpose): torch.onnx's success print
# contains a unicode check mark, which CRASHES any unicode-unaware Windows console mid-export.
# A training run must never depend on the launcher setting an environment variable
# (PYTHONIOENCODING), so the streams are reconfigured here, errors="replace" as the
# belt-and-braces (a display glitch is fine; a crash is not).
for _stream in (sys.stdout, sys.stderr):
    try:
        _stream.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass  # a stream without reconfigure (already wrapped or redirected) is left alone

class MovingAverage:
    """Fixed-window moving average over appended samples - one per tracked series.

    Keeps at most `window` samples (a deque with maxlen), so memory stays flat however long a
    run is, and serves *both* the wandb (200) and cmd (50) windows from that one buffer - the
    smaller window is always a suffix of the larger.

        m = MovingAverage(200);  m.add(v);  m.mean()  /  m.mean(50)  /  m.recent(50)
    """

    def __init__(self, window: int = 200):
        self._values = deque(maxlen=window)

    def add(self, value: float) -> None:
        self._values.append(float(value))

    def mean(self, n: int | None = None) -> float:
        """Mean of the last n samples (the whole window when n is None). 0.0 while empty."""
        values = list(self._values)[-n:] if n else list(self._values)
        return float(np.mean(values)) if values else 0.0

    def recent(self, n: int | None = None) -> list:
        """The last n samples as a plain list (all of them when n is None)."""
        return list(self._values)[-n:] if n else list(self._values)

    def __len__(self) -> int:
        return len(self._values)

def hex_to_ndarray(hex_data, shape=(84, 84, 1)):
    """Decodes hex string from Godot or returns raw array if already decoded."""
    if isinstance(hex_data, (str, np.str_)):
        byte_data = bytes.fromhex(str(hex_data))
        arr = np.frombuffer(byte_data, dtype=np.uint8).astype(np.float32)
        return arr.reshape(shape)
    return np.array(hex_data).astype(np.float32)


# --- DEBUG: save real decoded observation frames for visual inspection ---
# Opt-in via env var so this never runs by accident on a normal training pod.
# Saves .npy (guaranteed-present numpy, no new pip packages needed) to /workspace
# so it's retrievable via the S3 API after the container is gone, same as checkpoints/logs.
SAVE_DEBUG_FRAMES = os.environ.get("SAVE_DEBUG_FRAMES", "false").lower() == "true"
DEBUG_FRAME_DELAY_SEC = 60   # wait this long after env creation before saving anything
DEBUG_FRAME_COUNT = 500      # total frames to save, then stop
DEBUG_FRAME_DIR = Path("debug_frames")


class BTRGodotEnv(CleanRLGodotEnv):
    def __init__(self, stack_size=4, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.stack_size = stack_size
        self._set_num_agents()  # auto-detect from Godot handshake
        self.stack = None
        self._debug_frame_start_time = time.time()
        self._debug_frame_saved_count = 0
        if SAVE_DEBUG_FRAMES:
            DEBUG_FRAME_DIR.mkdir(parents=True, exist_ok=True)
            print(f"[DEBUG] Will save up to {DEBUG_FRAME_COUNT} raw observation frames to "
                  f"{DEBUG_FRAME_DIR} starting {DEBUG_FRAME_DELAY_SEC}s from now.")

    def _maybe_save_debug_frame(self, frame):
        """Saves the real, already-decoded observation array — not a re-render, not a
        screenshot taken separately — exactly what the CNN itself receives as input."""
        if not SAVE_DEBUG_FRAMES:
            return
        if self._debug_frame_saved_count >= DEBUG_FRAME_COUNT:
            return
        if time.time() - self._debug_frame_start_time < DEBUG_FRAME_DELAY_SEC:
            return
        np.save(DEBUG_FRAME_DIR / f"frame_{self._debug_frame_saved_count:04d}.npy", frame)
        self._debug_frame_saved_count += 1
        if self._debug_frame_saved_count == DEBUG_FRAME_COUNT:
            print(f"[DEBUG] Finished saving {DEBUG_FRAME_COUNT} debug frames to {DEBUG_FRAME_DIR}.")

    def _set_num_agents(self):
        # Count agents from raw Godot action spaces (parent wraps them into single-agent)
        if hasattr(self, 'envs') and len(self.envs) > 0:
            godot_env = self.envs[0]
            if hasattr(godot_env, 'action_spaces'):
                self.num_agents = len(godot_env.action_spaces)
                print(f'[DEBUG] num_agents = {self.num_agents} (from action_spaces list)')
                return
        self.num_agents = 1
        print(f'[DEBUG] num_agents = 1 (fallback)')

    @property
    def num_envs(self):
        """Total agent streams = Godot processes --- agents per process."""
        return self.n_parallel * self.num_agents

    def _format_info(self, info_list):
        formatted = {
            "Ignore": [],
            "First": [],
            "final_observation": [],
            "lifes_left_and_aliens_shot": [],
            "busy_lost_won": [],
            "in_game_score": [],
            "experiment_rewards": [],
            "godot_fps": [],  # physics ticks/sec measured by Sync (excludes Python wait)
            "frames_per_second": [],  # rendered frames/sec measured by Godot itself
            "reward_sums": [],  # per-episode total per reward key, from RLTrainingController
            "combat_stats": [],  # m9: process-LIFETIME combat counters (CombatComponent statics)
        }
        for env_info in info_list:
            formatted["Ignore"].append(env_info.get("Ignore", False))
            formatted["First"].append(env_info.get("First", False))
            formatted["lifes_left_and_aliens_shot"].append(env_info.get("lifes_left_and_aliens_shot", False))
            formatted["busy_lost_won"].append(env_info.get("busy_lost_won", "busy"))
            formatted["in_game_score"].append(env_info.get("in_game_score", 0))
            formatted["experiment_rewards"].append(env_info.get("experiment_rewards", None))
            formatted["godot_fps"].append(env_info.get("godot_fps", 0.0))
            formatted["frames_per_second"].append(env_info.get("frames_per_second", 0))
            formatted["reward_sums"].append(env_info.get("reward_sums", {}))
            formatted["combat_stats"].append(env_info.get("combat_stats", {}))
            f_obs_raw = env_info.get("final_observation", None)
            if f_obs_raw is not None:
                f_obs = hex_to_ndarray(f_obs_raw, shape=(84, 84, 1)).squeeze(-1)
            else:
                f_obs = None
            formatted["final_observation"].append(f_obs)
        return formatted

    def _process_obs(self, obs):
        """Decodes ALL agent observations ---- one frame per agent."""
        decoded_batch = []
        for i, ob in enumerate(obs):
            frame = hex_to_ndarray(ob, shape=(84, 84, 1))
            if i == 0:  # only track one fixed agent so saved frames are consecutive in time,
                self._maybe_save_debug_frame(frame)  # not different agents at the same instant
            decoded_batch.append(frame.squeeze(-1))
        return np.array(decoded_batch)

    def reset(self, seed=0):
        # Always recreate stack to match agent count
        self.stack = np.zeros((self.num_envs, self.stack_size, 84, 84), dtype=np.float32)
        obs, info_list = super().reset(seed=seed)
        processed_obs = self._process_obs(obs)
        for i in range(self.stack_size):
            self.stack[:, i, :, :] = processed_obs
        return self.stack.copy(), self._format_info(info_list)

    def step(self, actions):
        # actions: (num_envs, 1) = (n_parallel * num_agents, 1) ---- one per agent
        next_obs_raw, reward, terminated, truncated, info_list = super().step(actions)
        # The addon duplicates ONE `done` flag into BOTH the terminated and truncated
        # fields, so every episode end — including timeouts — reads as a TRUE terminal,
        # zeroing the value of timeout states. (site-packages even carries a
        # "TODO update API to term, trunc" comment), so every episode end — including
        # timeouts — read as a TRUE terminal, zeroing the value of timeout states
        # ("alive at the cap is worthless" rush bias). The info dict already carries
        # the reason via busy_lost_won ("lost"/"won" = eliminations, "timeout" = the
        # cap), so classify here: TIMEOUTS are truncations — the n-step machinery
        # (compute_discounted_rewards_batch + done_mem/trun_mem) already bootstraps
        # truncated chains from V(next) while zeroing terminal ones. Fall deaths go
        # through the elimination path and stay terminal. Local fix on purpose: this
        # file ships in the docker payload; patching site-packages would not.
        for i in range(len(terminated)):
            if terminated[i] or truncated[i]:
                env_info = info_list[i] if isinstance(info_list[i], dict) else {}
                if env_info.get("busy_lost_won") == "timeout":
                    terminated[i] = False
                else:
                    truncated[i] = False

        new_frames = self._process_obs(next_obs_raw)
        self.stack = np.roll(self.stack, shift=-1, axis=1)
        self.stack[:, -1, :, :] = new_frames

        for i in range(len(terminated)):
            if terminated[i] or truncated[i]:
                self.stack[i, :-1, :, :] = 0
        return self.stack.copy(), np.array(reward), terminated, truncated, self._format_info(info_list)

    @property
    def single_action_space(self):
        return self.single_action_space_parent.nvec[0]

    @property
    def single_action_space_parent(self):
        return super().single_action_space

    def set_curriculum(self, level: int, nums: list, strings: list):
        # https://gemini.google.com/share/60f697f5579b
        curriculum_payload = {
            "level": level,
            "stats": nums,
            "tags": strings
        }

        message = {
            "type": "call",
            "method": "update_curriculum",
            "args": [curriculum_payload]
        }

        # We iterate through the sub-environments (GodotEnv instances)
        for env in self.envs:
            # These are the correct internal methods for the godot_rl library
            env._send_as_json(message)
            env._get_json_dict()


def safe_get_gpus():
    """Wraps GPUtil.getGPUs() so machines without an NVIDIA GPU don't crash."""
    try:
        return GPUtil.getGPUs()
    except (OSError, Exception):
        return []

class TrainingMonitor:
    def __init__(self, num_envs=1):
        self.num_envs = num_envs
        self.start_time = time.time()

        # --- Step-rate tracking (for the AI env step/min rate) ---
        self.prev_step = 0
        self.prev_time = time.time()

        # --- Baseline Captures (System Idle State) ---
        gpus = safe_get_gpus()
        self.gpu_total_mem = gpus[0].memoryTotal / 1024 if gpus else 0
        self.ram_total_gb = psutil.virtual_memory().total / (1024 ** 3)

        self.baseline_ram = psutil.virtual_memory().used / (1024 ** 3)
        self.baseline_vram = gpus[0].memoryUsed / 1024 if gpus else 0

        # --- Trackers for Peaks ---
        self.max_temp = 0
        self.max_ram = 0
        self.max_vram = 0
        self.max_cpu = 0
        self.max_disk_read = 0.0
        self.max_disk_write = 0.0
        self.max_gpu_load = 0.0

        # --- Disk/Time Tracking ---
        self.last_disk_usage = psutil.disk_io_counters()
        self.last_timestamp = time.time()

        psutil.cpu_percent(interval=None, percpu=True)

    def _get_dynamic_layout(self):
        ram_str_example = f"{self.ram_total_gb:.1f}GB / {self.ram_total_gb:.1f}GB"
        col_1 = max(32, len(ram_str_example) + 8)
        col_2 = 15
        line_width = col_1 + col_2 + 25
        return col_1, col_2, line_width

    def _fmt_runtime(self, seconds):
        """Readable runtime as days/hours/min, dropping leading zero units."""
        total_minutes = int(seconds // 60)
        days, rest = divmod(total_minutes, 1440)
        hours, minutes = divmod(rest, 60)
        parts = []
        if days:
            parts.append(f"{days}days")
        if days or hours:
            parts.append(f"{hours}hours")
        parts.append(f"{minutes}min")
        return " ".join(parts)

    def update(self, global_step, decisions_per_s=None, ticks_per_s=None):
        """Prints the system dashboard.

        `decisions_per_s` is measured by the training loop and passed in; the AI env step
        rate is computed here from `global_step` deltas. Both cover the same interval.
        """
        now = time.time()

        # --- AI env step rate ---
        # 1 AI env step = one (obs, action, reward) transition for ONE agent, i.e. the same
        # unit as the loop's `total_timesteps`. So this is total_timesteps per minute.
        steps_delta = global_step - self.prev_step
        time_delta = now - self.prev_time
        ai_env_steps_per_min = steps_delta / time_delta * 60.0 if time_delta > 0 else 0.0
        self.prev_step = global_step
        self.prev_time = now

        # --- Fetch Stats ---
        gpus = safe_get_gpus()
        gpu = gpus[0] if gpus else None
        # GPUtil reads utilisation from nvidia-smi and reports it as a fraction 0..1. Drivers
        # without that metric return the string 'N/A', so only trust actual numbers. None
        # means "no GPU, or nothing to report" - the row below then degrades gracefully.
        gpu_load_pct = (gpu.load * 100.0) if gpu and isinstance(gpu.load, (int, float)) else None
        ram = psutil.virtual_memory()

        curr_cpu_pct = psutil.cpu_percent(interval=None)
        per_cpu_pct = psutil.cpu_percent(interval=None, percpu=True)
        cpu_freq_obj = psutil.cpu_freq()
        cpu_freq = cpu_freq_obj.current / 1000 if cpu_freq_obj else 0.0

        # --- Disk Logic ---
        dt = now - self.last_timestamp
        curr_disk_usage = psutil.disk_io_counters()
        # Only measure when the window is meaningful: the first call after __init__ has a ~1 ms
        # window, which turns an ordinary disk blip into a multi-GB/s number that then sits in the
        # Peak column for the rest of the run (the bogus "peak 4855.5MB/s").
        if curr_disk_usage and dt >= 0.1:
            r_speed = (curr_disk_usage.read_bytes - self.last_disk_usage.read_bytes) / (1024 ** 2) / dt
            w_speed = (curr_disk_usage.write_bytes - self.last_disk_usage.write_bytes) / (1024 ** 2) / dt
        else:
            r_speed = w_speed = 0.0
        if curr_disk_usage:
            self.last_disk_usage = curr_disk_usage
        self.last_timestamp = now

        # --- Memory Logic ---
        curr_ram_gb = ram.used / (1024 ** 3)
        curr_vram = gpu.memoryUsed / 1024 if gpu else 0

        # --- Update Peaks ---
        self.max_cpu = max(self.max_cpu, curr_cpu_pct)
        self.max_ram = max(self.max_ram, curr_ram_gb)
        self.max_vram = max(self.max_vram, curr_vram)
        self.max_disk_read = max(self.max_disk_read, r_speed)
        self.max_disk_write = max(self.max_disk_write, w_speed)
        if gpu:
            self.max_temp = max(self.max_temp, gpu.temperature)
        if gpu_load_pct is not None:
            self.max_gpu_load = max(self.max_gpu_load, gpu_load_pct)
        col_1, col_2, line_width = self._get_dynamic_layout()

        print("=" * line_width)
        print(f"STEP: {global_step:_} || RUNTIME: {self._fmt_runtime(now - self.start_time)}"
              f" || AI env step/min: {ai_env_steps_per_min:,.0f}")
        if decisions_per_s is not None:
            print(f"decisions/s {decisions_per_s:.2f} (per agent, incl. Python wait)")
        # The game's own clock. One tick is 1/60 s of game time at any speed_up, so this comes straight
        # off ticks/s - and it is the number that answers "how fast does the game actually run?",
        # which FPS does not (few frames can still fast-forward a lot of game time).
        if ticks_per_s is not None:
            print(f"game speed {ticks_per_s / 60.0:.2f}x (game time per real second; ticks/s / 60)")
        print("-" * line_width)

        if gpu:
            vram_pct = (curr_vram / self.gpu_total_mem) * 100 if self.gpu_total_mem > 0 else 0
            print(f"TEMP:  {f'{gpu.temperature:.1f}°C':<{col_1}} | {f'--':^{col_2}} | Peak: {self.max_temp:.1f}°C")
            print(
                f"VRAM:  {f'{curr_vram:.2f}GB / {self.gpu_total_mem:.1f}GB':<{col_1}} | {f'{vram_pct:.0f}%':^{col_2}} | Peak: {self.max_vram:.2f}GB")
            if gpu_load_pct is not None:
                print(f"GPU:   {f'{gpu_load_pct:.0f}% busy':<{col_1}} | {f'--':^{col_2}} | Peak: {self.max_gpu_load:.0f}%")
            else:
                print(f"GPU:   {'Utilisation unavailable':<{col_1}}")
        else:
            print(f"GPU:   {'No GPU detected':<{col_1}}")

        print(
            f"RAM:   {f'{curr_ram_gb:.1f}GB / {self.ram_total_gb:.1f}GB':<{col_1}} | {f'{ram.percent:.0f}%':^{col_2}} | Peak: {self.max_ram:.1f}GB")
        print(
            f"CPU:   {f'{curr_cpu_pct:.1f}% @ {cpu_freq:.1f}GHz':<{col_1}} | {f'--':^{col_2}} | Peak: {self.max_cpu:.1f}%")

        core_map = "".join(["[!]" if p > 90 else "[~]" if p > 50 else "[.]" for p in per_cpu_pct])
        cores_row = f"CORES: {core_map:<{col_1 + col_2 + 3}} | Threads: {len(per_cpu_pct)}"
        print(cores_row)
        # Pad the DISK row to the CORES row so both rows end on the same column.
        disk_row = (
            f"DISK:  Read: {r_speed:.1f}MB/s (peak {self.max_disk_read:.1f})"
            f" | Write: {w_speed:.1f}MB/s (peak {self.max_disk_write:.1f})")
        print(disk_row.ljust(len(cores_row)))
        print("=" * line_width)
        # Legend: the GPU number is a share of TIME, not of capacity, and the CORES
        # symbols were never explained. One line, so a pasted snippet reads.
        legend = ("ticks/s = physics FPS (1 tick = 1 _physics_process call)  ||  "
                  "FPS = rendered frames per second (what the player sees)")
        if gpu:
            legend = ("GPU%: time-busy in the last ~1s, NOT capacity  ||  " + legend)
        print(legend)
        print("CORES: [.] <50%   [~] >50%   [!] >90%")
        print()
        print()


"""
This is the Beyond The Rainbow algorithm from ICML 2025 (https://arxiv.org/abs/2411.03820)
originally this was the setup to play Mario Kart Wii but i adopted it for GODOT
"""


############################################## Networks Section

class FactorizedNoisyLinear(nn.Module):
    """ The factorized Gaussian noise layer for noisy-nets dqn. """

    def __init__(self, in_features: int, out_features: int, sigma_0=0.5, self_norm=False) -> None:
        super().__init__()
        self.in_features = in_features
        self.out_features = out_features
        self.sigma_0 = sigma_0

        # weight: w = \mu^w + \sigma^w . \epsilon^w
        self.weight_mu = nn.Parameter(torch.empty(out_features, in_features))
        self.weight_sigma = nn.Parameter(torch.empty(out_features, in_features))
        self.register_buffer('weight_epsilon', torch.empty(out_features, in_features))

        # bias: b = \mu^b + \sigma^b . \epsilon^b
        self.bias_mu = nn.Parameter(torch.empty(out_features))
        self.bias_sigma = nn.Parameter(torch.empty(out_features))
        self.register_buffer('bias_epsilon', torch.empty(out_features))

        if self_norm:
            self.reset_parameters_self_norm()
        else:
            self.reset_parameters()
        self.reset_noise()

        self.disable_noise()

    @torch.no_grad()
    def reset_parameters(self) -> None:
        # initialization is similar to Kaiming uniform (He. initialization) with fan_mode=fan_in
        scale = 1 / sqrt(self.in_features)

        init.uniform_(self.weight_mu, -scale, scale)
        init.uniform_(self.bias_mu, -scale, scale)

        init.constant_(self.weight_sigma, self.sigma_0 * scale)
        init.constant_(self.bias_sigma, self.sigma_0 * scale)

    @torch.no_grad()
    def reset_parameters_self_norm(self) -> None:
        # initialization is similar to Kaiming uniform (He. initialization) with fan_mode=fan_in

        nn.init.normal_(self.weight_mu, std=1 / math.sqrt(self.out_features))
        if self.bias_mu is not None:
            fan_in, _ = nn.init._calculate_fan_in_and_fan_out(self.weight_mu)
            bound = 1 / math.sqrt(fan_in)
            nn.init.uniform_(self.bias_mu, -bound, bound)

    @torch.no_grad()
    def _get_noise(self, size: int) -> Tensor:
        noise = torch.randn(size, device=self.weight_mu.device)
        # f(x) = sgn(x)sqrt(|x|)
        return noise.sign().mul_(noise.abs().sqrt_())

    @torch.no_grad()
    def reset_noise(self) -> None:
        # like in eq 10 and 11 of the paper
        epsilon_in = self._get_noise(self.in_features)
        epsilon_out = self._get_noise(self.out_features)
        self.weight_epsilon.copy_(epsilon_out.outer(epsilon_in))
        self.bias_epsilon.copy_(epsilon_out)

    @torch.no_grad()
    def disable_noise(self) -> None:
        self.weight_epsilon[:] = 0
        self.bias_epsilon[:] = 0

    def forward(self, input: Tensor) -> Tensor:
        # y = wx + d, where
        # w = \mu^w + \sigma^w * \epsilon^w
        # b = \mu^b + \sigma^b * \epsilon^b
        return F.linear(input,
                        self.weight_mu + self.weight_sigma * self.weight_epsilon,
                        self.bias_mu + self.bias_sigma * self.bias_epsilon)


class Dueling(nn.Module):
    """ The dueling branch used in all nets that use dueling-dqn. """

    def __init__(self, value_branch, advantage_branch):
        super().__init__()
        self.flatten = nn.Flatten()
        self.value_branch = value_branch
        self.advantage_branch = advantage_branch

    def forward(self, x, advantages_only=False):
        x = self.flatten(x)
        advantages = self.advantage_branch(x)
        if advantages_only:
            return advantages

        value = self.value_branch(x)
        return value + (advantages - torch.mean(advantages, dim=1, keepdim=True))


class ImpalaCNNResidual(nn.Module):
    """
    Simple residual block used in the large IMPALA CNN.
    """

    def __init__(self, depth, norm_func, activation=nn.ReLU):
        super().__init__()

        self.activation = activation()

        self.conv_0 = norm_func(nn.Conv2d(in_channels=depth, out_channels=depth, kernel_size=3, stride=1, padding=1))
        self.conv_1 = norm_func(nn.Conv2d(in_channels=depth, out_channels=depth, kernel_size=3, stride=1, padding=1))

    # @torch.autocast('cuda')
    def forward(self, x):
        x_ = self.conv_0(self.activation(x))

        x_ = self.conv_1(self.activation(x_))
        return x + x_


class ImpalaCNNBlock(nn.Module):
    """
    Three of these blocks are used in the large IMPALA CNN.
    """

    def __init__(self, depth_in, depth_out, norm_func, activation=nn.ReLU, layer_norm=False,
                 layer_norm_shapes=False):
        super().__init__()
        self.layer_norm = layer_norm

        self.conv = nn.Conv2d(in_channels=depth_in, out_channels=depth_out, kernel_size=3, stride=1, padding=1)
        self.max_pool = nn.MaxPool2d(3, 2, padding=1)

        if self.layer_norm:
            self.norm_layer1 = nn.LayerNorm(layer_norm_shapes[0])

        self.residual_0 = ImpalaCNNResidual(depth_out, norm_func=norm_func, activation=activation)
        self.residual_1 = ImpalaCNNResidual(depth_out, norm_func=norm_func, activation=activation)

    def forward(self, x):
        x = self.conv(x)

        if self.layer_norm:
            x = self.norm_layer1(x)

        x = self.max_pool(x)

        x = self.residual_0(x)

        x = self.residual_1(x)

        return x


class ImpalaCNNLargeIQN(nn.Module):
    """
    Implementation of the large variant of the IMPALA CNN introduced in Espeholt et al. (2018).
    """

    def __init__(self, in_depth, actions, model_size=2, spectral=True, device='cuda:0', num_tau=8, maxpool_size=6,
                 linear_size=512, ncos=64, layer_norm=True):
        super().__init__()

        self.start = time.time()
        self.model_size = model_size
        self.actions = actions
        self.device = device

        self.in_depth = in_depth

        conv_activation = nn.ReLU
        activation = nn.ReLU

        self.linear_size = linear_size
        self.num_tau = num_tau

        self.maxpool_size = maxpool_size

        self.layer_norm = layer_norm

        self.n_cos = ncos
        # self.pis = torch.FloatTensor([np.pi * i for i in range(self.n_cos)]).view(1, 1, self.n_cos).to(device)
        self.register_buffer('pis', torch.tensor([np.pi * i for i in range(self.n_cos)], dtype=torch.float32).view(1, 1,
                                                                                                                   self.n_cos))

        linear_layer = FactorizedNoisyLinear

        def identity(p):
            return p

        if spectral:
            norm_func = torch.nn.utils.parametrizations.spectral_norm
        else:
            norm_func = identity

        self.conv = nn.Sequential(
            ImpalaCNNBlock(in_depth, int(16 * model_size), norm_func=norm_func, activation=conv_activation, ),
            ImpalaCNNBlock(int(16 * model_size), int(32 * model_size), norm_func=norm_func, activation=conv_activation),
            ImpalaCNNBlock(int(32 * model_size), int(32 * model_size), norm_func=norm_func, activation=conv_activation),
            torch.nn.AdaptiveMaxPool2d((6, 6))
        )

        self.conv.add_module('conv_activation', activation())

        self.conv_out_size = int(32 * model_size * 6 * 6)

        self.cos_embedding = nn.Linear(self.n_cos, self.conv_out_size)

        self.linear_layersV = nn.Sequential()
        self.linear_layersA = nn.Sequential()

        self.linear_layersV.add_module('fc1V', linear_layer(self.conv_out_size, self.linear_size))
        self.linear_layersA.add_module('fc1A', linear_layer(self.conv_out_size, self.linear_size))

        if self.layer_norm:
            self.linear_layersV.add_module('LN_V', nn.LayerNorm(self.linear_size))
            self.linear_layersA.add_module('LN_A', nn.LayerNorm(self.linear_size))

        self.linear_layersV.add_module('actV', activation())
        self.linear_layersA.add_module('actA', activation())

        self.linear_layersV.add_module('fc2V', linear_layer(self.linear_size, 1))
        self.linear_layersA.add_module('fc2A', linear_layer(self.linear_size, actions))

        self.linear_layers = Dueling(self.linear_layersV, self.linear_layersA)

        self.to(device)

    def _get_conv_out(self, shape):
        o = self.conv(torch.zeros(1, *shape))
        return int(np.prod(o.size()))

    def forward(self, inputt, advantages_only=False):
        """
        Quantile Calculation depending on the number of tau

        Return:
        quantiles [ shape of (batch_size, num_tau, action_size)]
        taus [shape of ((batch_size, num_tau, 1))]

        """
        batch_size = inputt.size()[0]

        # print("Forward Func")
        inputt = inputt.float() / 255
        # print(input.abs().sum().item())

        x = self.conv(inputt)

        # print(x.device)
        x = x.view(batch_size, -1)

        cos, taus = self.calc_cos(batch_size, self.num_tau)  # cos shape (batch, num_tau, layer_size)
        cos = cos.view(batch_size * self.num_tau, self.n_cos)
        cos_x = torch.relu(self.cos_embedding(cos)).view(batch_size, self.num_tau,
                                                         self.conv_out_size)  # (batch, n_tau, layer)

        # x has shape (batch, layer_size) for multiplication ----> reshape to (batch, 1, layer)
        x = (x.unsqueeze(1) * cos_x).view(batch_size * self.num_tau, self.conv_out_size)

        out = self.linear_layers(x)

        # print(out.device)
        return out.view(batch_size, self.num_tau, self.actions), taus

    def qvals(self, inputs, advantages_only=False):
        quantiles, _ = self.forward(inputs, advantages_only)

        actions = quantiles.mean(dim=1)

        return actions

    def calc_cos(self, batch_size, n_tau=8):
        """
        Calculating the cosinus values depending on the number of tau samples
        """
        taus = torch.rand(batch_size, n_tau, 1, device=self.pis.device)  # (batch_size, n_tau, 1)

        # taus = torch.linspace(0.01, 1.0, 100).unsqueeze(0).repeat(batch_size, 1).unsqueeze(-1)

        cos = torch.cos(taus * self.pis)

        # assert cos.shape == (batch_size, n_tau, self.n_cos), "cos shape is incorrect"
        return cos, taus

    def save_checkpoint(self, name):
        # print('... saving checkpoint ...')
        torch.save(self.state_dict(), name + ".model")

    def load_checkpoint(self, name):
        # print('... loading checkpoint ...')
        self.load_state_dict(torch.load(name, map_location=self.device))


################# Now Entering the Prioritized Experience Replay Section

# SumTree
# a binary tree data structure where the parent----s value is the sum of its children
class SumTree():
    def __init__(self, size, procgen=False):
        self.index = 0
        self.size = size
        self.full = False  # Used to track actual capacity
        self.tree_start = 2 ** (size - 1).bit_length() - 1  # Put all used node leaves on last tree level
        self.sum_tree = np.zeros((self.tree_start + self.size,), dtype=np.float32)
        self.max = 1  # Initial max value to return (1 = 1^----)

    # Updates nodes values from current tree
    def _update_nodes(self, indices):
        children_indices = indices * 2 + np.expand_dims([1, 2], axis=1)
        self.sum_tree[indices] = np.sum(self.sum_tree[children_indices], axis=0)

    # Propagates changes up tree given tree indices
    def _propagate(self, indices):
        parents = (indices - 1) // 2
        unique_parents = np.unique(parents)
        self._update_nodes(unique_parents)
        if parents[0] != 0:
            self._propagate(parents)

    # Propagates single value up tree given a tree index for efficiency
    def _propagate_index(self, index):
        parent = (index - 1) // 2
        left, right = 2 * parent + 1, 2 * parent + 2
        self.sum_tree[parent] = self.sum_tree[left] + self.sum_tree[right]
        if parent != 0:
            self._propagate_index(parent)

    # Updates values given tree indices
    def update(self, indices, values):
        self.sum_tree[indices] = values  # Set new values
        self._propagate(indices)  # Propagate values
        current_max_value = np.max(values)
        self.max = max(current_max_value, self.max)

    # Updates single value given a tree index for efficiency
    def _update_index(self, index, value):
        self.sum_tree[index] = value  # Set new value
        self._propagate_index(index)  # Propagate value
        self.max = max(value, self.max)

    def append(self, value):
        self._update_index(self.index + self.tree_start, value)  # Update tree
        self.index = (self.index + 1) % self.size  # Update index
        self.full = self.full or self.index == 0  # Save when capacity reached
        self.max = max(value, self.max)

    # Searches for the location of values in sum tree
    def _retrieve(self, indices, values):
        children_indices = (indices * 2 + np.expand_dims([1, 2], axis=1))  # Make matrix of children indices
        # If indices correspond to leaf nodes, return them
        if children_indices[0, 0] >= self.sum_tree.shape[0]:
            return indices
        # If children indices correspond to leaf nodes, bound rare outliers in case total slightly overshoots
        elif children_indices[0, 0] >= self.tree_start:
            children_indices = np.minimum(children_indices, self.sum_tree.shape[0] - 1)
        left_children_values = self.sum_tree[children_indices[0]]
        successor_choices = np.greater(values, left_children_values).astype(
            np.int32)  # Classify which values are in left or right branches
        successor_indices = children_indices[
            successor_choices, np.arange(indices.size)]  # Use classification to index into the indices matrix
        successor_values = values - successor_choices * left_children_values  # Subtract the left branch values when searching in the right branch
        return self._retrieve(successor_indices, successor_values)

    # Searches for values in sum tree and returns values, data indices and tree indices
    def find(self, values):
        indices = self._retrieve(np.zeros(values.shape, dtype=np.int32), values)
        data_index = indices - self.tree_start
        return (self.sum_tree[indices], data_index, indices)  # Return values, data indices, tree indices

    def total(self):
        return self.sum_tree[0]


class PER:
    def __init__(self, size, device, n, envs, gamma, alpha=0.2, beta=0.4, framestack=4, imagex=84, imagey=84,
                 rgb=False):

        self.st = SumTree(size)
        self.data = [None for _ in range(size)]
        self.index = 0
        self.size = size

        # this is the number of frames, not the number of transitions
        # the technical size to ensure there are no errors with overwritten memory in theory is very high-
        # (2*framestack - overlap) * first_states + non_first_states
        # with N=3, framestack=4, size=1M, average ep length 20, we need a total frame storage of around 1.35M
        # this however is still pretty light given it uses discrete memory. Careful when using RGB though,
        # as you have to store every frame so memory usage will be notably higher.
        if rgb:
            self.storage_size = int(size * 4)
        else:
            self.storage_size = int(size * 1.25)
        self.gamma = gamma
        self.capacity = 0

        self.point_mem_idx = 0

        self.state_mem_idx = 0
        self.reward_mem_idx = 0

        self.imagex = imagex
        self.imagey = imagey

        self.max_prio = 1

        self.framestack = framestack

        self.alpha = alpha
        self.beta = beta
        self.eps = 1e-6  # small constant to stop 0 probability
        self.device = device

        self.last_terminal = [True for i in range(envs)]
        self.tstep_counter = [0 for i in range(envs)]

        self.n_step = n
        self.state_buffer = [[] for i in range(envs)]
        self.reward_buffer = [[] for i in range(envs)]

        if rgb:
            self.state_mem = np.zeros((self.storage_size, 3, self.imagey, self.imagex), dtype=np.uint8)
        else:
            self.state_mem = np.zeros((self.storage_size, self.imagey, self.imagex), dtype=np.uint8)
        self.action_mem = np.zeros(self.storage_size, dtype=np.int64)
        self.reward_mem = np.zeros(self.storage_size, dtype=float)
        self.done_mem = np.zeros(self.storage_size, dtype=bool)
        self.trun_mem = np.zeros(self.storage_size, dtype=bool)

        # everything here is stored as ints as they are just pointers to the actual memory
        # reward contains N values. The first value contains the action. The set of N contains the pointers for both
        # the reward and dones
        self.trans_dtype = np.dtype([('state', int, self.framestack), ('n_state', int, self.framestack),
                                     ('reward', int, self.n_step)])

        self.blank_trans = (np.zeros(self.framestack, dtype=int), np.zeros(self.framestack, dtype=int),
                            np.zeros(self.n_step, dtype=int))

        self.pointer_mem = np.array([self.blank_trans] * size, dtype=self.trans_dtype)

        self.overlap = self.framestack - self.n_step

        # the "technically correct" way to do this is to use the min priority in the whole buffer. However,
        # we instead just use the min from each batch. In our experience, this makes effectively no difference
        # and is significantly faster. The code is still here, but has been commented out
        # self.priority_min = [float('inf') for _ in range(2 * self.size)]

    def append(self, state, action, reward, n_state, done, trun, stream, prio=True):

        # append to memory
        self.append_memory(state, action, reward, n_state, done, trun, stream)

        # append to pointer
        self.append_pointer(stream, prio)

        if done or trun:
            self.finalize_experiences(stream)
            self.state_buffer[stream] = []
            self.reward_buffer[stream] = []

        self.last_terminal[stream] = done or trun

    # def _set_priority_min(self, idx, priority_alpha):
    #     idx += self.size
    #     self.priority_min[idx] = priority_alpha
    #     while idx >= 2:
    #         idx //= 2
    #         self.priority_min[idx] = min(self.priority_min[2 * idx], self.priority_min[2 * idx + 1])

    def append_pointer(self, stream, prio):

        while len(self.state_buffer[stream]) >= self.framestack + self.n_step and len(
                self.reward_buffer[stream]) >= self.n_step:
            # First array in the experience
            state_array = self.state_buffer[stream][:self.framestack]

            # Second array in the experience (starts after N frames)
            n_state_array = self.state_buffer[stream][self.n_step:self.n_step + self.framestack]

            # Reward array (first N rewards)
            reward_array = self.reward_buffer[stream][:self.n_step]

            # Add the experience to the list
            self.pointer_mem[self.point_mem_idx] = (np.array(state_array, dtype=int),
                                                    np.array(n_state_array, dtype=int),
                                                    np.array(reward_array, dtype=int))

            # self._set_priority_min(self.point_mem_idx, sqrt(self.max_prio))
            self.st.append(self.max_prio ** self.alpha)

            self.capacity = min(self.size, self.capacity + 1)
            self.point_mem_idx = (self.point_mem_idx + 1) % self.size

            # Remove the first state and reward from the buffers to slide the window
            self.state_buffer[stream].pop(0)
            self.reward_buffer[stream].pop(0)
            self.beta = 0

    def finalize_experiences(self, stream):
        # Process remaining states and rewards at the end of an episode
        while len(self.state_buffer[stream]) >= self.framestack and len(self.reward_buffer[stream]) > 0:
            # First array in the experience
            first_array = self.state_buffer[stream][:self.framestack]

            # Second array in the experience (Final `framestack` elements)
            second_array = self.state_buffer[stream][-self.framestack:]

            # Reward array
            reward_array = self.reward_buffer[stream][:]
            while len(reward_array) < self.n_step:
                reward_array.extend([0])

            # Add the experience
            self.pointer_mem[self.point_mem_idx] = (np.array(first_array, dtype=int), np.array(second_array, dtype=int),
                                                    np.array(reward_array, dtype=int))

            # self._set_priority_min(self.point_mem_idx, sqrt(self.max_prio))
            self.st.append(self.max_prio ** self.alpha)

            self.point_mem_idx = (self.point_mem_idx + 1) % self.size
            self.capacity = min(self.size, self.capacity + 1)

            # Remove the first state and reward from the buffers to slide the window
            self.state_buffer[stream].pop(0)
            if len(self.reward_buffer[stream]) > 0:
                self.reward_buffer[stream].pop(0)

    def append_memory(self, state, action, reward, n_state, done, trun, stream):

        if self.last_terminal[stream]:
            # add full transition
            for i in range(self.framestack):
                self.state_mem[self.state_mem_idx] = state[i]
                self.state_buffer[stream].append(self.state_mem_idx)
                self.state_mem_idx = (self.state_mem_idx + 1) % self.storage_size

            # remember n_step is not applied in this memory
            self.state_mem[self.state_mem_idx] = n_state[self.framestack - 1]
            self.state_buffer[stream].append(self.state_mem_idx)
            self.state_mem_idx = (self.state_mem_idx + 1) % self.storage_size

            self.action_mem[self.reward_mem_idx] = action
            self.reward_mem[self.reward_mem_idx] = reward
            self.done_mem[self.reward_mem_idx] = done
            self.trun_mem[self.reward_mem_idx] = trun

            self.reward_buffer[stream].append(self.reward_mem_idx)
            self.reward_mem_idx = (self.reward_mem_idx + 1) % self.storage_size

            self.tstep_counter[stream] = 0

        else:
            # just add relevant info
            self.state_mem[self.state_mem_idx] = n_state[self.framestack - 1]
            self.state_buffer[stream].append(self.state_mem_idx)
            self.state_mem_idx = (self.state_mem_idx + 1) % self.storage_size

            self.action_mem[self.reward_mem_idx] = action
            self.reward_mem[self.reward_mem_idx] = reward
            self.done_mem[self.reward_mem_idx] = done
            self.trun_mem[self.reward_mem_idx] = trun

            self.reward_buffer[stream].append(self.reward_mem_idx)
            self.reward_mem_idx = (self.reward_mem_idx + 1) % self.storage_size

    def sample(self, batch_size, count=0):

        # get total sumtree priority
        p_total = self.st.total()

        # first use sumtree prios to get the indices
        segment_length = p_total / batch_size
        segment_starts = np.arange(batch_size) * segment_length

        samples = np.random.uniform(0.0, segment_length, [batch_size]) + segment_starts

        prios, idxs, tree_idxs = self.st.find(samples)

        probs = prios / p_total

        # fetch the pointers by using indices
        pointers = self.pointer_mem[idxs]

        # Extract the pointers into separate arrays
        state_pointers = np.array([p[0] for p in pointers])
        n_state_pointers = np.array([p[1] for p in pointers])
        reward_pointers = np.array([p[2] for p in pointers])
        if self.n_step > 1:
            action_pointers = np.array([p[2][0] for p in pointers])
        else:
            action_pointers = np.array([p[2] for p in pointers])

        # get state info
        states = torch.tensor(self.state_mem[state_pointers], dtype=torch.uint8)
        n_states = torch.tensor(self.state_mem[n_state_pointers], dtype=torch.uint8)

        # reward and dones just use the same pointer. actions just use the first one
        rewards = self.reward_mem[reward_pointers]
        dones = self.done_mem[reward_pointers]
        truns = self.trun_mem[reward_pointers]
        actions = self.action_mem[action_pointers]

        # apply n_step cumulation to rewards and dones
        if self.n_step > 1:
            rewards, dones = self.compute_discounted_rewards_batch(rewards, dones, truns)

        # prob_min = self.priority_min[1] / p_total
        # max_weight = (prob_min * self.capacity) ** (-self.beta)

        # Compute importance-sampling weights w
        weights = (
                              self.capacity * probs) ** -self.alpha  # self.beta originally this was an accident but actually performed better
        # seems to perform better without this for some reason? This is disabled from the agent class

        weights = torch.tensor(weights / weights.max(), dtype=torch.float32,
                               device=self.device)  # Normalise by max importance-sampling weight from batch

        if torch.isnan(weights).any():
            # There is a very very small chance to sample something outside of the currently filled range before the
            # buffer is full. In this case, we just sample again. If this happens more than a couple of times,
            # something else is probably broken
            if count >= 5:
                raise Exception("Weights Contained NaNs!")
            return self.sample(batch_size, count + 1)

        # move to pytorch GPU tensors
        states = states.to(torch.float32).to(self.device)
        n_states = n_states.to(torch.float32).to(self.device)
        rewards = torch.tensor(rewards, dtype=torch.float32, device=self.device)
        dones = torch.tensor(dones, dtype=torch.bool, device=self.device)
        actions = torch.tensor(actions, dtype=torch.int64, device=self.device)

        # return batch
        return tree_idxs, states, actions, rewards, n_states, dones, weights

    # def compute_discounted_rewards_batch_no_loop(self, rewards_batch, dones_batch, truns_batch):
    #     """
    #     Compute discounted rewards for a batch using NumPy, in a vectorized manner.
    #
    #     Parameters:
    #       rewards_batch (np.ndarray): 2D array of rewards with shape (batch_size, n_step)
    #       dones_batch (np.ndarray): 2D array of dones with shape (batch_size, n_step)
    #       truns_batch (np.ndarray): 2D array of truncation flags with shape (batch_size, n_step)
    #
    #     Returns:
    #       discounted_rewards (np.ndarray): 1D array of discounted rewards for each batch element,
    #                                        computed only up to (and including) the first step
    #                                        where either dones or truncation occurs.
    #       cumulative_dones (np.ndarray): 1D boolean array indicating for each sample whether
    #                                      the break was due to a done event.
    #     """
    #     batch_size, n_step = rewards_batch.shape
    #
    #     # Compute a boolean mask indicating where a break occurs
    #     break_mask = (dones_batch == 1) | (truns_batch == 1)  # shape: (batch_size, n_step)
    #
    #     # For each sample, find the first index where break_mask is True.
    #     # If no break occurs in a sample, set the break index to n_step - 1.
    #     break_exists = break_mask.any(axis=1)
    #     break_indices = np.empty(batch_size, dtype=int)
    #     if np.any(break_exists):
    #         # np.argmax returns the first index where the value is maximum.
    #         break_indices[break_exists] = np.argmax(break_mask[break_exists], axis=1)
    #     break_indices[~break_exists] = n_step - 1
    #
    #     # Create a mask that is True for all steps up to (and including) the break index.
    #     j_idx = np.arange(n_step)  # shape: (n_step,)
    #     valid_mask = j_idx[None, :] <= break_indices[:, None]  # shape: (batch_size, n_step)
    #
    #     # Create discount factors: [gamma^0, gamma^1, ..., gamma^(n_step-1)]
    #     discounts = self.gamma ** np.arange(n_step)  # shape: (n_step,)
    #
    #     # Compute the discounted rewards and zero out entries after the break index.
    #     discounted = rewards_batch * discounts[None, :]  # broadcast to (batch_size, n_step)
    #     discounted *= valid_mask.astype(rewards_batch.dtype)
    #     discounted_rewards = np.sum(discounted, axis=1)
    #
    #     # For cumulative_dones, take the 'dones' value at the break index for each sample.
    #     cumulative_dones = break_mask[np.arange(batch_size), break_indices]
    #
    #     return discounted_rewards, cumulative_dones

    def compute_discounted_rewards_batch(self, rewards_batch, dones_batch, truns_batch):
        """
        Compute discounted rewards for a batch of rewards and dones.

        Parameters:
        rewards_batch (np.ndarray): 2D array of rewards with shape (batch_size, n_step)
        dones_batch (np.ndarray): 2D array of dones with shape (batch_size, n_step)

        Returns:
        np.ndarray: 1D array of discounted rewards for each element in the batch
        np.ndarray: 1D array of cumulative dones (True if any done is True in the sequence)
        """
        batch_size, n_step = rewards_batch.shape
        discounted_rewards = np.zeros(batch_size)
        cumulative_dones = np.zeros(batch_size, dtype=bool)

        for i in range(batch_size):
            cumulative_discount = 1
            for j in range(n_step):
                discounted_rewards[i] += cumulative_discount * rewards_batch[i, j]
                if dones_batch[i, j] == 1:
                    cumulative_dones[i] = True
                    break
                elif truns_batch[i, j] == 1:
                    break
                cumulative_discount *= self.gamma

        return discounted_rewards, cumulative_dones

    def update_priorities(self, idxs, priorities):
        priorities = priorities + self.eps

        # for idx, priority in zip(idxs, priorities):
        #     self._set_priority_min(idx - self.size + 1, sqrt(priority))

        if np.isnan(priorities).any():
            print("NaN found in priority!")
            print(f"priorities: {priorities}")

        self.max_prio = max(self.max_prio, np.max(priorities))
        self.st.update(idxs, priorities ** self.alpha)


############## A few smaller functions to assist the main program

class EpsilonGreedy:
    def __init__(self, eps_start, eps_steps, eps_final, action_space):
        self.eps = eps_start
        self.steps = eps_steps
        self.eps_final = eps_final
        self.action_space = action_space

    def update_eps(self):
        self.eps = max(self.eps - (self.eps - self.eps_final) / self.steps, self.eps_final)

    def choose_action(self):
        if np.random.random() > self.eps:
            return None
        else:
            return np.random.choice(self.action_space)


def randomise_action_batch(x, probs, n_actions):
    mask = torch.rand(x.shape) < probs

    # Generate random values to replace the selected elements
    random_values = torch.randint(0, n_actions, x.shape)

    # Apply the mask to replace elements in the tensor with random values
    x[mask] = random_values[mask]

    return x


def choose_eval_action(observation, eval_net, n_actions, device, rng):
    with torch.no_grad():
        state = T.tensor(observation, dtype=T.float).to(device)
        qvals = eval_net.qvals(state, advantages_only=True)
        x = T.argmax(qvals, dim=1).cpu()

        if rng > 0.:
            # Generate a mask with the given probability
            x = randomise_action_batch(x, 0.01, n_actions)

    return x


def create_network(input_dims, n_actions, spectral_norm, device, model_size, maxpool_size,
                   linear_size, num_tau, ncos, layer_norm=True):
    return ImpalaCNNLargeIQN(input_dims[0], n_actions, spectral=spectral_norm, device=device,
                             model_size=model_size, num_tau=num_tau, maxpool_size=maxpool_size,
                             linear_size=linear_size, ncos=ncos, layer_norm=layer_norm)


#################### The big ol agent class, be prepared

# Buffersize
# Sized to the training machine's RAM at the 84x84 observation resolution with
# n_parallel=4 (the author's original was 1_048_576; the buffer was briefly cut to
# 400_000 for a larger obs resolution and restored when the obs went back to 84x84).
class Agent:
    def __init__(self, n_actions, input_dims, device, num_envs, agent_name, total_frames, testing=False, batch_size=256
                 , rr=1, maxpool_size=6, lr=1e-4, target_replace=500, spectral=True, discount=0.997, taus=8,
                 model_size=2,
                 linear_size=512, ncos=64, non_factorised=False, replay_period=1, framestack=4, rgb=False, imagex=84,
                 imagey=84, per_alpha=0.2, max_mem_size=960_000, eps_steps=2_000_000, eps_disable=True, n=3,
                 munch_alpha=0.9, grad_clip=10, layer_norm=True, spi=1):

        self.per_alpha = per_alpha

        self.procgen = True if input_dims[1] == 64 else False
        self.grad_clip = grad_clip

        self.n_actions = n_actions
        self.input_dims = input_dims
        self.device = device
        self.agent_name = agent_name
        self.testing = testing

        self.layer_norm = layer_norm

        self.loading_checkpoint = False

        self.per_beta = 0.45

        self.replay_ratio = int(rr) if rr > 0.99 else float(rr)
        self.total_frames = total_frames
        self.num_envs = num_envs

        if self.testing:
            self.min_sampling_size = 8000
        else:
            self.min_sampling_size = 200000

        self.lr = lr

        # this is the number of env steps per grad step
        self.replay_period = replay_period
        self.replay_period_cnt = 0

        # samples per insert ratio (SPI)
        self.spi = spi

        # replay period is how many vectorized env steps we take before doing a grad step (int)
        # spi is how many grad steps we do when doing a grad step

        self.total_grad_steps = (self.total_frames - self.min_sampling_size) / (
                    (self.replay_period * self.num_envs) / self.spi)

        self.priority_weight_increase = (1 - self.per_beta) / self.total_grad_steps

        self.action_space = [i for i in range(self.n_actions)]
        self.learn_step_counter = 0

        self.chkpt_dir = ""

        self.n = n
        self.gamma = discount
        self.discount_anneal = False
        self.batch_size = batch_size

        self.model_size = model_size  # Scaling of IMPALA network
        self.maxpool_size = maxpool_size

        self.spectral_norm = spectral

        # this option is only available for non-impala. I could add it, but factorised seemed
        # to perform the same and is faster
        self.non_factorised = non_factorised

        self.ncos = ncos

        self.entropy_tau = 0.03
        self.lo = -1
        self.alpha = munch_alpha

        # 1 Million rounded to the nearest power of 2 for tree implementation
        self.max_mem_size = max_mem_size

        self.replace_target_cnt = target_replace  # This is the number of grad steps - could be a little jank
        # when changing num_envs/batch size/replay ratio

        # Best used value is 32000 frames per replace. For bs 256, this is 500. For bs 16, this is every 8000!

        self.num_tau = taus

        if not self.loading_checkpoint and not self.testing:
            self.eps_start = 1.0
            # divided by 4 is due to frameskip
            self.eps_steps = eps_steps
            self.eps_final = 0.01
        else:
            self.eps_start = 0.00
            self.eps_steps = eps_steps
            self.eps_final = 0.00

        self.eps_disable = eps_disable
        self.epsilon = EpsilonGreedy(self.eps_start, self.eps_steps, self.eps_final, self.action_space)

        self.linear_size = linear_size

        self.framestack = framestack
        self.rgb = rgb
        self.memory = PER(self.max_mem_size, device, self.n, num_envs, self.gamma, alpha=self.per_alpha,
                          beta=self.per_beta, framestack=self.framestack, rgb=self.rgb, imagex=imagex, imagey=imagey)
        # One-time "buffer full" announcement flag.
        self.buffer_full_printed = False

        self.network_creator_fn = partial(create_network, self.input_dims, self.n_actions, self.spectral_norm,
                                          self.device, self.model_size, self.maxpool_size, self.linear_size,
                                          self.num_tau, self.ncos, layer_norm=self.layer_norm)

        self.net = self.network_creator_fn()
        self.tgt_net = self.network_creator_fn()

        self.optimizer = optim.Adam(self.net.parameters(), lr=self.lr, eps=0.005 / self.batch_size)  # 0.00015

        self.net.train()

        self.eval_net = None

        for param in self.tgt_net.parameters():
            param.requires_grad = False

        self.env_steps = 0
        self.grad_steps = 0

        self.replay_ratio_cnt = 0
        self.eval_mode = False

    def prep_evaluation(self):
        self.eval_net = deepcopy(self.net)
        self.disable_noise(self.eval_net)

    @torch.no_grad()
    def reset_noise(self, net):
        for m in net.modules():
            if isinstance(m, FactorizedNoisyLinear):
                m.reset_noise()

    @torch.no_grad()
    def disable_noise(self, net):
        for m in net.modules():
            if isinstance(m, FactorizedNoisyLinear):
                m.disable_noise()

    def choose_action(self, observation):
        # this chooses an action for a batch. Can be used with a batch of 1 if needed though
        with T.no_grad():
            if not self.eval_mode:
                self.reset_noise(self.net)

            state = T.tensor(observation, dtype=T.float).to(self.net.device)

            qvals = self.net.qvals(state, advantages_only=True)
            # Diagnostics for wandb (utility/mean_q_MA) - the standard QR-DQN
            # value-collapse companion.
            self.last_q_mean = float(qvals.mean().item())
            # Entropy equivalent for QR-DQN: a DQN-family policy has no action
            # distribution, so classic policy entropy is undefined. The useful
            # equivalents are the actions/* usage histogram (behavioral entropy -
            # already logged) and this Q-SPREAD (mean over batch of max-Q minus
            # mean-Q): ~0 = the net is indifferent between actions
            # (high-entropy behavior), large = committed/decisive. Plus epsilon.
            self.last_q_spread = float((qvals.max(dim=1).values - qvals.mean(dim=1)).mean().item())
            x = T.argmax(qvals, dim=1).cpu()

            # epsilon actions are disabled after 100M frames
            if self.env_steps < self.min_sampling_size or (self.env_steps < 25000000 and self.eps_disable):
                probs = self.epsilon.eps
                x = randomise_action_batch(x, probs, self.n_actions)

            return x

    def store_transition(self, state, action, reward, next_state, done, trun, stream, prio=True):

        if self.rgb:
            # expand dims to create "framestack" dim, so it works with my replay buffer
            state = np.expand_dims(state, axis=0)
            next_state = np.expand_dims(next_state, axis=0)

        self.memory.append(state, action, reward, next_state, done, trun, stream, prio=prio)

        self.epsilon.update_eps()
        self.env_steps += 1

        if self.env_steps == self.min_sampling_size + 100:
            print("Training is running successfully!")

        # One-time announcement when the replay ring reaches capacity: from here on
        # new samples overwrite old ones, so the run's log can answer "was the
        # buffer already full when the rate changed?" without guessing.
        if not self.buffer_full_printed and self.memory.capacity >= self.memory.size:
            self.buffer_full_printed = True
            print(f"[BUFFER] replay buffer full: {self.memory.size:,} transitions "
                  f"at env_steps {self.env_steps:,} - the ring starts overwriting now")

    def replace_target_network(self):
        self.tgt_net.load_state_dict(self.net.state_dict())

    def save_model(self):
        self.net.save_checkpoint(self.agent_name + "_" + str(int((self.env_steps // 250000))) + "M")

    def save_checkpoint(self, path, steps, wandb_run_id=None):
        """Saves full resumable checkpoint: model + optimizer + training state."""
        torch.save({
            "steps": steps,
            "grad_steps": self.grad_steps,
            "model_state_dict": self.net.state_dict(),
            "optimizer_state_dict": self.optimizer.state_dict(),
            "wandb_run_id": wandb_run_id,
        }, path)
        print(f"[CHECKPOINT] Saved to '{path}' at step {steps:_}")

    def load_checkpoint(self, path, device):
        """Loads model + optimizer state from a checkpoint. Returns saved steps and wandb_run_id."""
        ckpt = torch.load(path, map_location=device)
        self.net.load_state_dict(ckpt["model_state_dict"])
        self.tgt_net.load_state_dict(ckpt["model_state_dict"])  # keep target net in sync
        self.optimizer.load_state_dict(ckpt["optimizer_state_dict"])
        steps = ckpt.get("steps", 0)
        wandb_run_id = ckpt.get("wandb_run_id", None)
        # replay buffer is not saved ---- env_steps reset to 0 so buffer refills before learning resumes
        # this causes a ~200k step re-exploration phase on resume, which is an inherent BTR limitation
        self.env_steps = 0
        # restore grad_steps for correct target network sync and logging
        self.grad_steps = ckpt.get("grad_steps", 0)
        # set epsilon to near-zero so agent exploits learned policy instead of exploring randomly
        self.loading_checkpoint = True
        self.epsilon.eps = self.epsilon.eps_final
        print(f"[CHECKPOINT] Loaded from '{path}'")
        print(f"[CHECKPOINT] Resuming at step {steps:_}, wandb_run_id={wandb_run_id}")
        return steps, wandb_run_id

    def load_models(self, name):
        self.net.load_checkpoint(name)
        self.tgt_net.load_checkpoint(name)

    def learn(self):
        if self.replay_period != 1:
            if self.replay_period_cnt == 0:
                for i in range(self.spi):
                    self.learn_call()
            self.replay_period_cnt = (self.replay_period_cnt + 1) % self.replay_period
        else:
            for i in range(self.spi):
                self.learn_call()

    def learn_call(self):
        if self.env_steps < self.min_sampling_size:
            return

        self.reset_noise(self.tgt_net)

        if self.grad_steps % self.replace_target_cnt == 0:
            self.replace_target_network()

        idxs, states, actions, rewards, next_states, dones, weights = self.memory.sample(self.batch_size)

        # use this code to check your states are correct!
        # If you apply BTR to a custom env and don't check your states first, you are killing both
        # trees and your own time

        # plt.imshow(states[0][0].unsqueeze(dim=0).cpu().permute(1, 2, 0))
        # plt.show()
        #
        # plt.imshow(states[0][1].unsqueeze(dim=0).cpu().permute(1, 2, 0))
        # plt.show()
        #
        # plt.imshow(states[0][2].unsqueeze(dim=0).cpu().permute(1, 2, 0))
        # plt.show()
        #
        # plt.imshow(states[1][0].unsqueeze(dim=0).cpu().permute(1, 2, 0))
        # plt.show()
        #
        # plt.imshow(states[2][0].unsqueeze(dim=0).cpu().permute(1, 2, 0))
        # plt.show()

        self.optimizer.zero_grad()

        # Perform a single forward pass with gradients
        q_k, taus = self.net(states)  # q_k: (batch_size, num_tau, n_actions)

        # Detach q_k for target computation to avoid tracking gradients
        q_k_detached = q_k.detach()

        with torch.no_grad():

            Q_targets_next, _ = self.tgt_net(next_states)

            # (batch, num_tau, actions)
            q_t_n = Q_targets_next.mean(dim=1)

            actions = actions.unsqueeze(1)
            rewards = rewards.unsqueeze(1)
            dones = dones.unsqueeze(1)
            weights = weights.unsqueeze(1)

            # calculate log-pi
            logsum = torch.logsumexp(
                (q_t_n - q_t_n.max(1)[0].unsqueeze(-1)) / self.entropy_tau, 1).unsqueeze(-1)  # logsum trick
            # assert logsum.shape == (self.batch_size, 1), "log pi next has wrong shape: {}".format(logsum.shape)
            tau_log_pi_next = (q_t_n - q_t_n.max(1)[0].unsqueeze(-1) - self.entropy_tau * logsum).unsqueeze(1)

            pi_target = F.softmax(q_t_n / self.entropy_tau, dim=1).unsqueeze(1)

            Q_target = (self.gamma ** self.n * (
                    pi_target * (Q_targets_next - tau_log_pi_next) * (~dones.unsqueeze(-1))).sum(2)).unsqueeze(1)

            # assert Q_target.shape == (self.batch_size, 1, self.num_tau)

            q_k_target = q_k_detached.mean(dim=1)  # (batch_size, n_actions)
            v_k_target = q_k_target.max(1)[0].unsqueeze(-1)
            tau_log_pik = q_k_target - v_k_target - self.entropy_tau * torch.logsumexp(
                (q_k_target - v_k_target) / self.entropy_tau, 1).unsqueeze(-1)

            # assert tau_log_pik.shape == (self.batch_size, self.n_actions), "shape instead is {}".format(
            # tau_log_pik.shape)
            munchausen_addon = tau_log_pik.gather(1, actions)

            # calc munchausen reward:
            munchausen_reward = (
                    rewards + self.alpha * torch.clamp(munchausen_addon, min=self.lo, max=0)).unsqueeze(-1)
            # assert munchausen_reward.shape == (self.batch_size, 1, 1)
            # Compute Q targets for current states
            Q_targets = munchausen_reward + Q_target

        # Get expected Q values from local model
        Q_expected = q_k.gather(2, actions.unsqueeze(-1).expand(self.batch_size, self.num_tau, 1))
        # assert Q_expected.shape == (self.batch_size, self.num_tau, 1)

        # Quantile Huber loss
        td_error = Q_targets - Q_expected
        loss_v = torch.abs(td_error).sum(dim=1).mean(dim=1).detach()
        # assert td_error.shape == (self.batch_size, self.num_tau, self.num_tau), "wrong td error shape"
        huber_l = calculate_huber_loss(td_error, 1.0, self.num_tau)
        quantil_l = abs(taus - (td_error.detach() < 0).float()) * huber_l / 1.0

        loss = quantil_l.sum(dim=1).mean(dim=1, keepdim=True)  # , keepdim=True if per weights get multipl

        # PER weights
        loss = loss * weights.to(self.net.device)

        loss = loss.mean()
        # The objective for wandb (utility/td_loss_MA) - sampled once per
        # exchange in the main loop.
        self.last_loss = float(loss.item())

        # update PER prios
        self.memory.update_priorities(idxs, loss_v.cpu().detach().numpy())

        loss.backward()

        torch.nn.utils.clip_grad_norm_(self.net.parameters(), self.grad_clip)
        self.optimizer.step()

        self.grad_steps += 1
        if self.grad_steps % 10000 == 0:
            print("Completed " + str(self.grad_steps) + " gradient steps")


def calculate_huber_loss(td_errors, k=1.0, taus=8):
    """
    Calculate huber loss element-wisely depending on kappa k.
    """
    loss = torch.where(td_errors.abs() <= k, 0.5 * td_errors.pow(2), k * (td_errors.abs() - 0.5 * k))
    assert loss.shape == (td_errors.shape[0], taus, taus), "huber loss has wrong shape"
    return loss


def huber_loss(td_errors, k=1.0):
    """
    Calculate huber loss element-wisely depending on kappa k.
    """
    loss = torch.where(td_errors.abs() <= k, 0.5 * td_errors.pow(2), k * (td_errors.abs() - 0.5 * k))
    return loss


def non_default_args(args, parser):
    result = []
    # args to exclude from the agent name (infrastructure args, not algorithm hyperparams)
    exclude = {"env_path", "checkpoint", "track", "wandb_project_name", "seed",
               "torch_deterministic", "include_evals", "eval_envs", "num_eval_episodes",
               "analy", "num_envs", "frames", "repeat", "device", "testing",
               "framestack", "exp_name"}
    for arg in vars(args):
        if arg in exclude:
            continue
        user_val = getattr(args, arg)
        default_val = parser.get_default(arg)
        if user_val != default_val and default_val != "NameThisGame":
            result.append(f"{arg}={user_val}")
    return ', '.join(result)


def format_arguments(arg_string):
    arg_string = arg_string.replace('=', '')
    arg_string = arg_string.replace('True', '1')
    arg_string = arg_string.replace('False', '0')
    arg_string = arg_string.replace(', ', '_')
    return arg_string


def append_resume_step(step: int):
    # requires wandb to be imported and a run to be active
    raw = wandb.run.config.get("interrupted_training_at_steps", "")
    if raw:
        existing = [s.strip() for s in raw.split(",") if s.strip().replace("_", "").isdigit()]
    else:
        existing = []
    existing.append(f"{step:_}")
    wandb.config.update(
        {"interrupted_training_at_steps": ", ".join(existing)},
        allow_val_change=True
    )


def _shield_sigint() -> None:
    """Best-effort: while saving state on a stop/crash, a further Ctrl+C must not kill
    the save. On Windows a console Ctrl+C reaches EVERY attached process at once: the
    Godot games die first, Python then sees a connection reset from env.step, and the
    still-pending interrupt can arrive INSIDE the save handler, killing the crash
    handler at its first print (observed once: nothing was uploaded). SIG_IGN
    makes any further interrupt during the save a no-op. An interrupt already in flight
    cannot be retracted, which is why these handlers save BEFORE printing anything and
    the periodic 250k local checkpoint remains the net of last resort."""
    try:
        signal.signal(signal.SIGINT, signal.SIG_IGN)
    except Exception:
        pass  # non-main-thread or unsupported platform: nothing to do


def export_policy_onnx(agent, path: str) -> str:
    """Export the CURRENT policy to ONNX on a throwaway CPU copy of the net.

    One policy_latest.onnx per run: overwritten locally at every checkpoint, uploaded to
    wandb only ONCE at exit/crash. The file lives wherever the run runs (run dir locally,
    pod volume on RunPod - download it from there mid-run); wandb is only the off-site
    one-shot copy. Observing a mid-run policy = download the onnx, wire onnx_brain.tscn, F5.

    Reuses export_onnx.py's machinery (same graph contract, same exportability fixes), with
    three in-training differences:
      * the export steps MUTATE the net (spectral materialisation, adaptive-pool swap), so they
        run on a fresh CPU copy built from the live net's state_dict - the training net and its
        spectral-norm parametrisations are never touched;
      * no probe files and no onnxruntime verification here - the full check stays
        `python export_onnx.py --checkpoint ...` afterwards, on demand;
      * prints are ASCII-only on purpose: a cp1252 console crashes on unicode
        prints, and a training run must never depend on PYTHONIOENCODING.
    """
    import export_onnx as ex  # lazy import: it re-imports this file as a module, which is safe
    device = torch.device("cpu")  # never the training GPU: no contention, no VRAM spike
    sd = {k: v.detach().to("cpu") for k, v in agent.net.state_dict().items()}
    net = create_network(agent.input_dims, agent.n_actions, bool(agent.spectral_norm), device,
                         agent.model_size, agent.maxpool_size, agent.linear_size,
                         agent.num_tau, agent.ncos, layer_norm=bool(agent.layer_norm))
    net.eval()
    net.load_state_dict(sd)          # strict on purpose: a mismatch must fail loudly
    # Zero the noisy-net epsilons AFTER the load: state_dict() carries those
    # buffers, so zeroing before the load gets clobbered by the checkpoint's
    # current random draw and the export becomes a frozen exploration-noise
    # sample instead of the mean policy.
    for m in net.modules():          # deterministic export: zero the noisy epsilons
        if hasattr(m, "disable_noise"):
            m.disable_noise()
    policy = ex.OnnxPolicy(net, agent.framestack, 84, 84).eval()
    ex.freeze_taus(net, agent.num_tau)
    ex.materialize_spectral(net)
    ex.make_pool_exportable(net, agent.framestack)
    flat = np.zeros((1, agent.framestack * 84 * 84), dtype=np.float32)  # content is irrelevant, only the trace shape matters
    st = np.zeros(1, dtype=np.float32)
    # external_data=False is mandatory (see export_onnx.py): the addon's bundled ORT cannot
    # load the .onnx.data sidecar file the default writes.
    # NOTE: with dynamo=True these input_names are ADVISORY — the
    # exported port names follow OnnxPolicy.forward's signature in THIS directory's copy of
    # export_onnx.py. An older payload copy (param named "state_outs") produced files with a
    # differently-named state port than a newer one ("state_ins"). The Godot brain binds the
    # port by descriptor, so both work; keep the port [1]-shaped and second. Verify identity
    # via the probe: `python export_onnx.py --checkpoint <pth> --out <onnx>` writes a
    # .probe.json with steps/wandb_run_id — the "which policy is this?" identity card.
    torch.onnx.export(policy, (torch.from_numpy(flat), torch.from_numpy(st)), path,
                      input_names=["obs", "state_ins"], output_names=["output", "state_outs"],
                      opset_version=18, dynamo=True, external_data=False)
    return path


def main():
    # --- BATCH 4: curriculum variables (mirrors PPO exactly) ---
    # The curriculum ladder: ONE axis moves per level (see difficulty_*.tres and
    # difficulty_plan.md), same map for every level.
    include_curriculum_learning = True
    # Per-level escalation gates, level -> (win/loss gate, score gate). See difficulty_plan.md.
    # The ladder: health L1-3 (20/40/60 HP), damage L4-5 (10->16->18), health L6-7
    # (80/100 = HP parity), rear multiplier L8-10 (x2->x4->x5->x6; full backstab
    # identity restored at L10 = full parity). Low NPC damage early = mistake-
    # recoverable fights, so the novice fight goes EV-positive inside the
    # exploration budget.
    # EVERY gate demands 93% of the 200-game window (m29, owner-ratified; was
    # 100% since m18). Rationale: the last 7% is mostly the variance tail (bad
    # spawn draws, unlucky reads) plus epsilon-greedy noise, and demanding its
    # elimination over-trains the policy on each level's OWN data distribution -
    # which is a stepping stone, not the final target (the ladder climbs and the
    # distributions keep changing; edge-case perfection at level k is wasted
    # capacity against level k+1). 93% still demands near-mastery: at most ~14
    # non-wins in the 200-game window, timeouts counted as not-won. The m18-era
    # reason for the strict gate (ladder fired before skills consolidated) is
    # answered by the small per-level steps + the 93% bar, not by perfection.
    # The score gate is wired as an OR with 9999 as the no-op
    # value; the escalation snapshots still record the score for tuning the legs
    # back on with real data later. TODO: eventually drop the score legs entirely
    # and replace them with player_lost_hp_MAverage thresholds (damage-taken-based
    # mastery).
    # CRITICAL: the gates dict lists levels you can escalate FROM, so the TERMINAL
    # level must have NO entry. m34: the 15-level course ends at level 15
    # (guard-heavy endgame, hunter share capped at 30% so the stationary majority
    # keeps the find skill exercised) - the last escalation is 14 -> 15, and the
    # terminal level is ungated so it converges for as long as the run lives.
    # 0.80 uniform (m38, owner-ratified): the R16 rule — over-converging a
    # stepping-stone level's distribution is unlearning waste, and the high
    # levels carry a structural terrain tax (occlusion searches, stuck
    # geometry, elevated spawns: ~5-10% of episodes at L10+ per the m37 L11
    # read) that no fighting skill recovers — the 0.90 gate ground m37
    # ~17M+ steps on L11 for the last 0.10. Below 0.80 too many flaws ride
    # up the ladder (owner's floor); the bound is safe because L15 stays the
    # UNGATED terminal where consolidation happens anyway. Honest watch: 40
    # losses per 200-game window at 0.80; a level that plateaus 10-15M below
    # its gate (the R10 signal) still gets examined, not the gate lowered.
    curriculum_gates = {
        1: (0.8, 9999), 2: (0.8, 9999), 3: (0.8, 9999), 4: (0.8, 9999), 5: (0.8, 9999),
        6: (0.8, 9999), 7: (0.8, 9999), 8: (0.8, 9999), 9: (0.8, 9999), 10: (0.8, 9999),
        11: (0.8, 9999), 12: (0.8, 9999), 13: (0.8, 9999), 14: (0.8, 9999),
    }
    # No minimum dwell: the 200-game moving average is itself the qualifier - a
    # level the agent cannot handle keeps that average low by itself.
    curriculum_min_time_seconds = 0
    curriculum_lvl2_sent_counter = 0
    # Episodes finished when the last escalation happened. A level is only judged once the
    # moving-average window is entirely from that level - otherwise the previous level's ratio
    # clears the next gate instantly and the whole ladder fires at once.
    curriculum_episodes_at_escalation = 0

    parser = argparse.ArgumentParser()

    # environment setup
    parser.add_argument('--exp_name', type=str, default=os.path.basename(__file__).rstrip(".py"))
    # game is hardcoded ---- not a CLI arg so it doesn't pollute the wandb config
    game = "AshenArena"
    parser.add_argument("--env_path", type=str, default=None)
    parser.add_argument('--num_envs', type=int, default=1)
    parser.add_argument('--frames', type=int, default=2000000000)
    parser.add_argument('--eval_envs', type=int, default=2)

    parser.add_argument('--bs', type=int, default=256)

    parser.add_argument('--repeat', type=int, default=0)

    parser.add_argument('--framestack', type=int, default=4)

    # agent setup
    parser.add_argument('--device', type=str, default=None)
    parser.add_argument('--nstep', type=int, default=3)
    parser.add_argument('--maxpool_size', type=int, default=6)
    parser.add_argument('--lr', type=float, default=1e-4)
    parser.add_argument('--testing', type=bool, default=False)
    parser.add_argument('--munch_alpha', type=float, default=0.9)
    parser.add_argument('--grad_clip', type=int, default=10)

    parser.add_argument('--spectral', type=int, default=1)
    parser.add_argument('--discount', type=float, default=0.997)
    parser.add_argument('--taus', type=int, default=8)
    parser.add_argument('--c', type=int, default=500)
    parser.add_argument('--linear_size', type=int, default=512)
    parser.add_argument('--model_size', type=float, default=2)

    parser.add_argument('--ncos', type=int, default=64)
    parser.add_argument('--per_alpha', type=float, default=0.2)
    parser.add_argument('--per_beta_anneal', type=int, default=0)
    parser.add_argument('--layer_norm', type=int, default=0)
    parser.add_argument('--eps_steps', type=int, default=20_000_00)
    parser.add_argument('--eps_disable', type=int, default=1)

    # --- BATCH 1: tracking + reproducibility ---
    from distutils.util import strtobool
    parser.add_argument('--track', type=lambda x: bool(strtobool(x)), default=True,
                        help="Whether to log to Weights & Biases")
    parser.add_argument('--wandb_project_name', type=str, default='AshenArena_t1')
    parser.add_argument('--seed', type=int, default=1)
    parser.add_argument('--torch_deterministic', type=lambda x: bool(strtobool(x)), default=True)
    parser.add_argument('--checkpoint', type=str, default=None,
                        help="Path to a .pth checkpoint file to resume training from")

    args = parser.parse_args()

    arg_string = non_default_args(args, parser)
    formatted_string = format_arguments(arg_string)
    print(formatted_string)

    envs = args.num_envs
    bs = args.bs
    c = args.c
    lr = args.lr
    framestack = args.framestack
    device_name = args.device
    nstep = args.nstep
    maxpool_size = args.maxpool_size
    munch_alpha = args.munch_alpha
    grad_clip = args.grad_clip
    spectral = args.spectral
    discount = args.discount
    linear_size = args.linear_size
    taus = args.taus
    model_size = args.model_size
    frames = args.frames // 4
    ncos = args.ncos
    per_alpha = args.per_alpha
    eps_steps = args.eps_steps
    eps_disable = args.eps_disable
    layer_norm = args.layer_norm

    frame_name = str(int(args.frames / 1000000)) + "M"

    agent_name = "BTR_" + game + frame_name

    replay_period = 64 / envs
    spi = 1

    if len(formatted_string) > 2:
        agent_name += '_' + formatted_string

    print("Agent Name:" + str(agent_name))
    testing = args.testing

    monitor = TrainingMonitor(num_envs=envs)
    print()
    monitor.update(global_step=0)

    # --- BATCH 1: run identity, seeds, wandb init ---
    run_name = f"{args.exp_name}__{args.seed}__{int(time.time())}"

    random.seed(args.seed)
    np.random.seed(args.seed)
    torch.manual_seed(args.seed)
    torch.backends.cudnn.deterministic = args.torch_deterministic

    # --- BATCH 3b: peek at checkpoint for wandb run id before init ---
    resumed_wandb_run_id = None
    if args.checkpoint:
        args.checkpoint = str(Path(args.checkpoint).resolve())  # resolve before os.chdir() changes cwd
        _ckpt_peek = torch.load(args.checkpoint, map_location="cpu")
        resumed_wandb_run_id = _ckpt_peek.get("wandb_run_id", None)
        del _ckpt_peek
        print(f"[CHECKPOINT] Peeked at checkpoint: wandb_run_id={resumed_wandb_run_id}")

    if args.track:
        wandb.init(
            project=args.wandb_project_name,
            name=run_name,
            id=resumed_wandb_run_id,
            resume="allow" if resumed_wandb_run_id else None,
            config={**vars(args)},
            save_code=True,
            settings=wandb.Settings(console="wrap")
        )
        if include_curriculum_learning:
            wandb.config.update({"#curriculum_gates": str(curriculum_gates)})
    # --- end BATCH 1 additions ---

    # Creates a new directory for results and models. `save_outputs` is the single
    # gate for every artefact this run produces: --track=False is a pure Python-side
    # debug run, so it must create no folder, no .model and no .npy.
    save_outputs = args.track and not testing
    if save_outputs:
        counter = 0
        while True:
            if counter == 0:
                new_dir_name = agent_name
            else:
                new_dir_name = f"{agent_name}_{counter}"
            if not os.path.exists(new_dir_name):
                break
            counter += 1
        os.mkdir(new_dir_name)
        print(f"Created directory: {new_dir_name}")
        os.chdir(new_dir_name)

    if testing:
        # goes easy on the PC when debugging
        envs = 2
        num_envs = 2
        eval_every = 11580000
        n_steps = 11560000
        bs = 32
    else:
        num_envs = envs
        n_steps = frames
        eval_every = 250_000  # <<<<<<<<<<<<<<<<<-------------------------- qucik debugging | original: eval_every = 250_000

    print("Currently Playing Game: " + str(game))

    if (device_name == None):
        gpu = "0"
        device = torch.device('cuda:' + gpu if torch.cuda.is_available() else 'cpu')
        print(f"\n if this says cuda it means you are using the GPU for the training: {device}\n")
        #print(f"\nDevice: {device}. If this does not say (cuda), you should be worried."
              #f" Running this on CPU is extremely slow\n")
            # TODO: test if this is only true for the Wii Emulator pipeline or also for the Godot pipeline
    else:
        device = torch.device(device_name)
        print(f"\nDevice: {device}")

    # env = DolphinEnv(envs)
    # The arguments here go to CleanRLGodotEnv via super()
    env = BTRGodotEnv(stack_size=4, env_path=args.env_path, show_window=True,
                      n_parallel=envs)  # speedup=10 -> using this in here overwrites the speedup thats set in the sync node

    # num_envs now reflects total agent streams (Godot processes x agents per process)
    num_envs = env.num_envs

    print(
        env.single_observation_space)  # AttributeError
    print(env.single_action_space)

    # original n_actions=env.action_space[0].n
    agent = Agent(n_actions=env.single_action_space, input_dims=[framestack, 84, 84], device=device, num_envs=num_envs,
                  agent_name=agent_name, total_frames=n_steps, testing=testing, batch_size=bs, lr=lr,
                  maxpool_size=maxpool_size, target_replace=c, spectral=spectral, discount=discount, taus=taus,
                  model_size=model_size, linear_size=linear_size, ncos=ncos, replay_period=replay_period,
                  framestack=framestack, per_alpha=per_alpha, layer_norm=layer_norm,
                  eps_steps=eps_steps, eps_disable=eps_disable, n=nstep,
                  munch_alpha=munch_alpha, grad_clip=grad_clip, imagex=84, imagey=84, spi=spi)

    scores_temp = []
    # First report early, so a debugging run shows real numbers within seconds instead of
    # waiting for the full interval (the old modulo also only landed every 3rd interval, see
    # known_issues O). After the first one the cadence is the normal 42k steps.
    next_report_at = 2000
    # Same early-then-42k cadence as next_report_at, tracked separately: this gates the CSV
    # row + wandb reward-snapshot table/bar so they log once per report instead of once per
    # loop iteration. The block below was missing this gate entirely (only checked
    # `len(scores) > 0`, true almost from the start), so it re-serialized a growing
    # wandb.Table roughly every `num_envs` steps instead of every 42,000, which
    # caused a runaway slowdown and repeated "Artifact already exists" spam.
    next_snapshot_at = 2000
    next_checkpoint_at = 250_000  # periodic checkpoint cadence (see BATCH 3a save below)
    last_steps = 0
    last_time = time.time()
    # Window accumulators for the Godot-side rates: the info's ticks/s and FPS are
    # ~1 s samples taken at the moment of a step, so printing "the current step's
    # sample" swings wildly in bursty phases. Averaging every sample since the
    # previous report makes the printed numbers the window truth, comparable
    # across runs and against the AI env step/min.
    ticks_window_sum = 0.0
    ticks_window_n = 0
    fps_window_sum = 0.0
    fps_window_n = 0
    # Loop-time breakdown (see metrics_plan.md): the logs cannot see WHERE the
    # per-exchange time goes without this. env_step_time includes obs hex-decode
    # + pipe I/O; learn_time is the amortized
    # agent.learn() (its internal cadence gates the real work); other = the remainder of the
    # window wall time (report/CSV/curriculum blocks, buffer inserts, etc.).
    env_step_time_sum = 0.0
    learn_time_sum = 0.0
    act_time_sum = 0.0
    loop_window_n = 0
    episodes = 0
    # One ONNX per run, overwritten at every checkpoint. Local during the run; wandb
    # receives it only once, at exit or crash - the same one-shot pattern as checkpoint.pth.
    onnx_path = "policy_latest.onnx"
    current_eval = 0
    monitor.num_envs = num_envs  # correct agent count for FPS division
    scores_count = [0 for _ in range(num_envs)]
    window = 200  # moving average window for the eval block
    observation, info = env.reset()
    # Authoritative start level: the trainer states level 1 explicitly at startup, so
    # the arena scene's initial_difficulty default (an editor-session setting) can
    # never steer a run. UNCONDITIONAL: with the ladder off
    # (include_curriculum_learning=False) this call is the ONLY thing that pins the
    # training level. To train at another fixed level, change it HERE, not in
    # the scene (arena.tscn's default only governs editor sessions).
    env.set_curriculum(1, [1, 2, 3],
                       ["placeholder_1", "placeholder_2", "placeholder_3"])
    processes = []

    # --- BATCH 3b: load checkpoint if provided, else start fresh ---
    if args.checkpoint:
        print(f"Resuming from checkpoint: {args.checkpoint}")
        steps, _ = agent.load_checkpoint(args.checkpoint, device)
        next_eval = ((steps // eval_every) + 1) * eval_every
        print(f"Resumed at steps={steps:_}, next eval at {next_eval:_}")
        if args.track:
            append_resume_step(steps)  # log the step we're resuming from, mirrors PPO
    else:
        steps = 0
        next_eval = eval_every

    # --- BATCH 2: PPO-aligned tracking variables ---
    moving_avg_window_size_wandb = 200
    # Wandb log cadence (steps). Every panel is MovingAverage(200-episode)-smoothed
    # (or a trailing-window share / monotone scalar), so no signal shorter than one
    # MA window - ~20k steps at ~100-step episodes, up to ~100k in timeout-heavy
    # phases - is resolvable at ANY logging frequency. Logging once per episode
    # therefore oversamples the same smoothed value hundreds of times and dominates
    # wandb storage (~292k rows x ~70 keys per 50M-step run). 25k steps is slightly
    # finer than one MA window in the normal regime and a touch finer than the CSV
    # snapshot cadence (42k), so every wandb x-point has a near-twin CSV row; short
    # validation runs stay readable. The tracker starts at -CADENCE so the first
    # eligible episode end logs immediately (warmup gate still applies).
    # Credibility constant for the two per-hit skill panels: the divisor is
    # (MA200 hits + K), i.e. the true per-hit ratio shrunk by its own sample
    # size, hits/(hits+K). Sparse windows (few landed hits) can no longer show
    # beautiful per-hit averages: a 2-hit window reads ~9% of its ratio.
    # K = 0.1 hits/ep -> the panel shows half its full per-hit scale at 20
    # hits per 200 episodes. Display-only: nothing in training sees this.
    HIT_CREDIBILITY_K = 0.1

    WANDT_LOG_EVERY_STEPS = 25_000
    steps_last_wandb_log = -WANDT_LOG_EVERY_STEPS
    moving_avg_window_size_cmd = 50
    # win = every enemy dead (1.0); a death OR a timeout = not-won (0.0). One number that
    # cannot be gamed by stalling - see ziva_mds/metrics_plan.md.
    busy_lost_won_map = {"lost": 0, "won": 1, "timeout": 0}
    # Both start empty: seeding a 0 injected a phantom loss and a phantom 0-score
    # into the averages (the first real win would have read as 0.5).
    # Kept as MovingAverage objects, not lists: the class owns the window and serves both
    # widths, so there is no more inline slicing at the log sites. (Names kept for a minimal diff.)
    won_lost_list = MovingAverage(moving_avg_window_size_wandb)
    ingame_score_list = MovingAverage(moving_avg_window_size_wandb)
    scores = MovingAverage(moving_avg_window_size_wandb)
    # Per-reward telemetry (metrics_plan.md). Godot reports raw per-episode totals per agent;
    # all arithmetic happens here: one MovingAverage per reward key, plus the outcome counts
    # (raw, for the CSV) and their shares (200-episode window, like the win/loss chart).
    contrib = {}
    outcome_count = {"won": 0, "lost": 0, "timeout": 0}
    outcome_avg = {k: MovingAverage(moving_avg_window_size_wandb) for k in outcome_count}
    # Successful-backstab COUNTS per episode: the reward-based panel becomes
    # incomparable the moment the reward size changes. The count is derived -
    # per-episode reward total / per-event reward value - both already
    # arrive from Godot. Plain scalar arithmetic; numpy/torch would be overhead for one
    # division. Every episode adds a sample (0 when no backstab), so the mean is a true
    # per-episode average from the start.
    backstab_count_series = MovingAverage(moving_avg_window_size_wandb)
    # Per-reward COUNT series: the mean_* columns are VALUE sums; for keys whose
    # per-event value is a fixed dict constant the event COUNT is recoverable as
    # episode_sum / dict_value. One MovingAverage per countable key, the
    # sample added for every ended episode (0 when the key did not fire), so count_<key> is a
    # true per-episode event rate over the same 200-game window as mean_<key>.
    count_series = {}
    # Computed-value keys are NOT countable by division: enemy_lost_hp pays (hp/max)^2 x[1..1.5]
    # per hit and player_lost_hp pays -1/-2 by angle, so their sums are not multiples of the
    # dict entry. Their true counts arrive from Godot as dedicated 1.0-valued counter keys
    # (enemy_hits, player_hits_taken - give_counter, never paid), which ARE countable.
    # idle_window and block_hold are ALSO skipped: they are applied inside Godot's get_reward(),
    # never via give_reward, so they never enter the episode ledger - a count column for them
    # would sit at 0.0000 forever (a dead column reads as "event never happens", see
    # mean_successful_stun). Zero-valued keys are excluded automatically by the abs()>0 filter.
    # survived_timeout: COMPUTED per agent as 0.5 x (HP/max) - the sum is not a
    # multiple of the dict's 0.5, so a count column would read as a fractional count.
    COUNT_SKIP_KEYS = {"enemy_lost_hp", "player_lost_hp", "idle_window", "block_hold",
                       "survived_timeout"}
    # Decisions per episode: the survival trend at a glance. Per stream:
    # fleet-step delta between that stream's episode ends, divided by the number of streams
    # (steps advance by one decision per stream per exchange). Exact when all streams are
    # alive; only the staggered very first episodes per stream are approximate.
    episode_length_series = MovingAverage(moving_avg_window_size_wandb)
    # m40 telemetry: episode length counted ONLY for timeout outcomes. Ratio of its
    # moving mean to episode_length_MA's over the same 200-game window = the
    # TRANSITION-WEIGHTED timeout share (frameworks 40's law: episode rates lie -
    # long episodes dominate the buffer; timeout(500-ish) episodes outweigh short
    # kill episodes ~10:1 at equal episode frequency).
    timeout_episode_length_series = MovingAverage(moving_avg_window_size_wandb)
    last_episode_end_steps = {}
    # Hit tripwire: "0 landed hits for 200+ games = we have a problem".
    # Counts ended episodes fleet-wide since the last episode with >= 1 enemy hit; prints a
    # loud WARN at the threshold, then every further 500 games. Only armed when the running
    # build declares the enemy_hits key (an older binary must not spam false warnings).
    games_since_last_hit = 0
    # Action-usage histogram: BTR itself chooses the actions
    # (agent.choose_action) - no Godot change needed. Rolling window of chosen action ids,
    # O(1) per append via the counts array; shares logged per episode end (actions/<name>).
    # Surfaces behavior composition directly ("stopped attacking", "jump-spam loop").
    action_window = deque()
    # 9 actions since m20: JUMP is parked in Godot's agent_actions.gd — keep this
    # list in lockstep with it (ID-INDEXED: index == action id; the Godot table
    # currently has 10 ids: punch at 8, jump restored at 9 for m27). Reordering the
    # names would mislabel every chart; the importance list is display priority only.
    ACTION_NAMES = ["move_fwd", "move_left", "move_back", "move_right",
                    "attack", "block", "turn_left", "turn_right", "punch", "jump"]
    # The list must cover EVERY action id the game can emit (ID-INDEXED:
    # index == action id). A stale table here indexes out of range the first
    # time an uncovered id is chosen (m27: jump restored in the game, the
    # first id-9 action crashed the run at step 72) — fail at BOOT instead.
    assert len(ACTION_NAMES) == env.single_action_space, (
        "ACTION_NAMES is out of lockstep with the game's action table "
        "(%d names vs %d actions) - every action id needs a telemetry bucket."
        % (len(ACTION_NAMES), env.single_action_space))
    action_counts = [0] * len(ACTION_NAMES)
    ACTION_WINDOW = 4096   # ~450 exchanges of 9 envs
    ACTION_IMPORTANCE = [4, 8, 5, 6, 7, 0, 1, 3, 2, 9]
    # TD loss + mean Q series: one MovingAverage sample per exchange, logged as
    # utility/td_loss_MA + utility/mean_q_MA. The quantile Huber loss IS the
    # objective; mean Q is the standard collapse/explosion diagnostic.
    td_loss_series = MovingAverage(moving_avg_window_size_wandb)
    q_mean_series = MovingAverage(moving_avg_window_size_wandb)
    q_spread_series = MovingAverage(moving_avg_window_size_wandb)
    # Combat stats -> CSV: Godot reports process-LIFETIME counters per stream
    # (same values for every stream of a process). At each CSV row we sum the
    # streams' current values and write the DELTA since the previous row (fleet totals
    # for the window); the first row has no baseline and writes zeros.
    last_combat_totals = {}
    # Absolute on purpose: wandb.save() resolves a relative path against ITS base_path (the run
    # directory), while this file is created in the working directory - a relative path would
    # silently save nothing. Resolved here, at definition time.
    csv_path = Path("run_metrics.csv").resolve()
    csv_handle = None
    csv_header_written = False
    if args.track:
        csv_handle = open(csv_path, "w", newline="", encoding="utf-8")
        # policy="live": rows reach the run directory as the run goes, so an interrupt still
        # leaves a usable CSV behind. This MUST come after csv_path is assigned - an
        # earlier version had it in the wandb.init block above, before csv_path
        # existed (UnboundLocalError on the very first run).
        wandb.save(str(csv_path), policy="live")
    experiment_rewards = None
    # Defaults so the curriculum-learning check (which can run before the first
    # % 42_000 print block ever executes) always has a value to compare against.
    moving_win_loss_ratio = 0.0
    avg_ingame_score = 0.0

    if testing:
        from torchsummary import summary
        summary(agent.net, (framestack, 84, 84))

    # --- BATCH 3a: wrap training loop for safe interrupt handling ---
    try:
        while steps < n_steps:
            steps += num_envs
            _t_act = time.perf_counter()
            try:
                action = agent.choose_action(observation)
            except Exception as e:
                print(f"Error: {e}")
                print(f"Observation: {observation}")
                raise Exception("Stop! Error Occurred")
            act_time_sum += time.perf_counter() - _t_act
            # m9 instrumentation: action histogram + mean Q (one sample per exchange)
            for a_id in action.tolist():
                ai = int(a_id)
                if len(action_window) >= ACTION_WINDOW:
                    action_counts[action_window.popleft()] -= 1
                action_window.append(ai)
                action_counts[ai] += 1
            if getattr(agent, "last_q_mean", None) is not None:
                q_mean_series.add(agent.last_q_mean)
            if getattr(agent, "last_q_spread", None) is not None:
                q_spread_series.add(agent.last_q_spread)

            # Godot RL Agents is kind of build for synced envs - but maybe async would boost performance a little?
            # probably depends on the FPS https://gemini.google.com/share/99a01df49587 so i will test it with synced first
            # env.step_async(action)
            # agent.learn()
            # observation_, reward, done_, trun_, info = env.step_wait()

            _t_env = time.perf_counter()
            observation_, reward, done_, trun_, info = env.step(
                action.cpu().numpy().reshape(-1, 1)  # reshape (num_envs,) -> (num_envs, 1), mirrors PPO
            )
            env_step_time_sum += time.perf_counter() - _t_env

            # Window sample for the averaged ticks/s + FPS below (see the init comment).
            ticks_window_sum += info.get("godot_fps", [0.0])[0] if "godot_fps" in info else 0.0
            ticks_window_n += 1
            fps_window_sum += info.get("frames_per_second", [0])[0] if "frames_per_second" in info else 0
            fps_window_n += 1
            _t_learn = time.perf_counter()
            agent.learn()
            learn_time_sum += time.perf_counter() - _t_learn
            if getattr(agent, "last_loss", None) is not None:
                td_loss_series.add(agent.last_loss)
            loop_window_n += 1
            
            #print("reward, done_, trun_, info ")
            #print(reward, done_, trun_, info )

            # --- Reward-dict capture + print: PYTHON owns the reward-dict log —
            # the run's log lives here, and this is the table the
            # trainer actually trains with, read straight from the handshake.
            # Godot's [RL CONFIG] block no longer carries the reward table.
            # UNGATED on purpose (was args.track-only): a no-wandb run must still
            # log the dict, and the backstab-counter divisor (bs_value, line ~2113)
            # reads experiment_rewards — gating it silently zeroed that chart.
            if experiment_rewards is None:
                for er in info["experiment_rewards"]:
                    if er is not None:
                        experiment_rewards = er
                        print("[REWARD DICT] " + json.dumps(experiment_rewards, indent=2, sort_keys=True))
                        if args.track:
                            wandb.config.update({"#experiment_rewards": str(experiment_rewards)})
                        break

            # --- BATCH 2: busy_lost_won tracking (mirrors PPO exactly) ---

            try:  # note: BTR info is a dict-of-lists from _format_info(), not a list of dicts like PPO
                for stream in range(num_envs):
                    if info["busy_lost_won"][stream] in ["lost", "won", "timeout"]:
                        won_lost_list.add(busy_lost_won_map[info["busy_lost_won"][stream]])
                        ingame_score_list.add(info["in_game_score"][stream])
                        # The episode that just ended: its per-reward totals and its outcome.
                        outcome = info["busy_lost_won"][stream]
                        if outcome not in outcome_count:
                            # Never crash on an unexpected outcome value: count and chart it.
                            outcome_count[outcome] = 0
                            outcome_avg[outcome] = MovingAverage(moving_avg_window_size_wandb)
                        outcome_count[outcome] += 1
                        for other in outcome_count:
                            outcome_avg[other].add(1.0 if other == outcome else 0.0)
                        if experiment_rewards:
                            # Seed every reward key the game declares, so the CSV header - written on
                            # the first row - already has a column for keys that have not fired yet.
                            # Without this a late-firing key (a backstab, an hour in) would add a
                            # column mid-file and silently shift every value after it.
                            for declared, value in experiment_rewards.items():
                                # action_repeat is a training setting, not a reward. Filtered by
                                # NAME, not by type: Godot's own JSON parser coerces every number to
                                # float, so if anything in the chain ever coerced floats to ints a
                                # type filter would silently drop every reward key and leave all the
                                # contrib charts flat at zero with no error.
                                if str(declared) != "action_repeat":
                                    contrib.setdefault(str(declared), MovingAverage(moving_avg_window_size_wandb))
                        sums = info.get("reward_sums", [{}] * num_envs)[stream] or {}
                        for key, value in sums.items():
                            # str() is not cosmetic: these keys arrive from Godot as StringName
                            # objects, and wandb cannot build a table from those.
                            contrib.setdefault(str(key), MovingAverage(moving_avg_window_size_wandb)).add(value)
                        # Zero-fill the seeded keys this episode did NOT pay:
                        # without this, mean_<key> was the average over only the episodes
                        # that PAID it (mean_episode_won and mean_episode_lost sat at
                        # exact +1.5/-1.5 ceiling simultaneously - "impossible" until you
                        # see it is a conditional mean). With the fill, every mean_* is a
                        # true per-episode average and event rates read directly off it.
                        for seeded_key in list(contrib.keys()):
                            if str(seeded_key) not in {str(k) for k in sums.keys()}:
                                contrib[seeded_key].add(0.0)
                        # Backstab count for this episode (see the series' init comment).
                        bs_total = float(sums.get("successful_backstab", 0.0))
                        bs_value = float(experiment_rewards.get("successful_backstab", 0.0)) if experiment_rewards else 0.0
                        backstab_count_series.add(bs_total / bs_value if bs_value != 0.0 else 0.0)
                        # Generic count series: same division the backstab
                        # series does, applied to every seeded key with a non-zero fixed dict
                        # value (computed-value keys are excluded - see COUNT_SKIP_KEYS; their
                        # true counts come from Godot's 1.0-valued counter keys instead).
                        if experiment_rewards:
                            for seeded_key in list(contrib.keys()):
                                val = float(experiment_rewards.get(seeded_key, 0.0))
                                if abs(val) > 0.0 and seeded_key not in COUNT_SKIP_KEYS:
                                    count_series.setdefault(seeded_key, MovingAverage(moving_avg_window_size_wandb)).add(
                                        float(sums.get(seeded_key, 0.0)) / val)
                        # Episode length in decisions (see the series' init comment). The
                        # FIRST episode of each stream is skipped, not sampled as 0: there is
                        # no previous end to diff against (the old .get(stream, steps) default
                        # produced a bogus 0 -> max(1, ...) -> 1.0 sample; the test run's first
                        # CSV row showed episode_length 1.0000 from exactly this).
                        if stream in last_episode_end_steps:
                            _ep_len = max(1.0, (steps - last_episode_end_steps[stream]) / max(1, num_envs))
                            episode_length_series.add(_ep_len)
                            if outcome == "timeout":
                                timeout_episode_length_series.add(_ep_len)
                            else:
                                timeout_episode_length_series.add(0.0)
                        last_episode_end_steps[stream] = steps
                        # Hit tripwire (see init comment): armed only when the build declares
                        # the key, so the currently-running binary cannot false-alarm.
                        if experiment_rewards and "enemy_hits" in experiment_rewards:
                            if float(sums.get("enemy_hits", 0.0)) > 0.0:
                                games_since_last_hit = 0
                            else:
                                games_since_last_hit += 1
                                if games_since_last_hit == 200 or (
                                        games_since_last_hit > 200
                                        and (games_since_last_hit - 200) % 500 == 0):
                                    print(f"[WARN] agent landed 0 hits for the last "
                                          f"{games_since_last_hit} games - attacks never connect "
                                          f"(count_series['enemy_hits'] window is flat 0)")
            except Exception as e:
                print(f'BTR info parsing error: {e}')
                print(f'info keys: {list(info.keys()) if info else "None"}')

            # ====================================================================================
            # BTR LEARNING PATH -- DO NOT DELETE.
            #
            # WARNING: this block LOOKS like leftover on-policy PPO code (a PPO mirror
            # needs no replay buffer of its own), but it is BTR's actual learning path —
            # it has been deleted once by mistake under exactly that assumption and had
            # to be restored, together with the "observation = observation_" line at the
            # end of it. Never remove it when editing the curriculum gate above.
            #
            # Without it NOTHING is learned: the replay buffer never fills, env_steps stays 0,
            # learn_call() always returns at its min_sampling_size guard, no gradient step ever
            # runs, and epsilon never decays --- so every action is a uniform random one and the
            # network output is discarded. Training looked healthy for ~2.5 h and learned nothing.
            # The per-stream data it needs (Ignore, First, final_observation) is produced by
            # BTRGodotEnv._format_info() above; the wrapper's reset/step return the same stacked
            # observation here as in 1_1, so the shapes are identical.
            # Mirrors 1_1/BTR_1_1.py lines 1731-1743 (the script that solved SpaceInvaders).
            # Keep the two in sync. See ziva_mds/known_issues.md -> issue N.
            # ====================================================================================
            for stream in range(num_envs):
                # 1. Skip if the 'Ignore' flag is set (handled as a list of bools by the wrapper)
                if info["Ignore"][stream]:
                    continue

                # 2. Reset the starting observation if it's the first frame of an episode
                if info["First"][stream]:
                    observation[stream] = observation_[stream]

                # 3. Handle Truncation: Use final_observation if it exists, else use current frame
                if trun_[stream] and info["final_observation"][stream] is not None:
                    next_obs = info["final_observation"][stream]
                else:
                    next_obs = observation_[stream]

                # 4. Store the transition
                agent.store_transition(observation[stream], action[stream], reward[stream],
                                       next_obs, done_[stream], trun_[stream], stream=stream)

            # Advance the state
            observation = observation_
            # ============================== END BTR LEARNING PATH ==============================

            for i in range(num_envs):
                scores_count[i] += reward[i]
                if done_[i] or trun_[i]:
                    scores.add(scores_count[i])  # the old [score, steps] pair: steps was never read
                    scores_temp.append(scores_count[i])
                    # RESET the per-episode accumulator: without this, every episode's
                    # "score" is the cumulative reward since launch, and "avg score"
                    # reads as a huge impossible number while games are being won.
                    # With the reset, "BTR avg score" becomes the
                    # TRUE mean reward per episode - which also reconciles it against the
                    # reward_sums telemetry (whose mean_* columns read multi-episode mixtures:
                    # m4 and m3 both showed episode_won AND episode_lost at ceiling in the same
                    # window - impossible per-episode) and exposes the idle_window cost directly.
                    scores_count[i] = 0.0
                    episodes += 1

                    current_avg = scores.mean(moving_avg_window_size_wandb)
                    moving_win_loss_ratio = won_lost_list.mean(moving_avg_window_size_wandb)
                    avg_ingame_score = ingame_score_list.mean(moving_avg_window_size_wandb)

                    # First chart point only once the window is FULL: before that,
                    # "mean over the last 200" is really "mean over the 3 games
                    # so far" - game 1 winning put a phantom 1.0 spike at the start of the
                    # win_ratio chart. The escalation gate is unaffected (it has its own
                    # games_on_this_level >= 200 guard); this only changes what the chart shows.
                    if (args.track and len(won_lost_list) >= moving_avg_window_size_wandb
                            and steps - steps_last_wandb_log >= WANDT_LOG_EVERY_STEPS):
                        # TODO: if several envs end their episodes at the same step then wandb receives several y-values for 1 x-value (the current step) but its not a real problem and unlikely
                        payload = {
                            "charts/moving_avg_reward": current_avg,
                            "charts/moving_win_loss_ratio": moving_win_loss_ratio,
                            "charts/moving_avg_game_score": avg_ingame_score,
                            "charts/curriculum_level": curriculum_lvl2_sent_counter + 1,
                        }
                        # Panel naming: every panel fed by MovingAverage(200) says so in
                        # its name (_MA suffix); raw scalars do not. actions/* is the one
                        # deliberate exception: each point is the EXACT share of the
                        # trailing ACTION_WINDOW decisions - not a MovingAverage across
                        # episodes - so it carries no _MA.
                        #   counts_MA/landed_hits        - hits the agent landed, MA(200)
                        #   counts_MA/perfect_backstab   - one-hit backstab KILLS (below)
                        #   counts_MA/*                  - other event-rate charts
                        #   utility/episode_length_MA   - decisions per episode
                        #   utility/player_lost_hp_MA   - hit-taken value sum
                        #   utility/timeout_MA          - timeout share of the last 200 games
                        #   utility/td_loss_MA / mean_q_MA / q_spread_MA - optimizer health
                        #   utility/epsilon             - RAW scalar, deliberately no _MA
                        if "enemy_hits" in count_series:
                            payload["counts_MA/landed_hits"] = count_series["enemy_hits"].mean(moving_avg_window_size_wandb)
                        # Retired-payment events (whiff, stun, block, parry, exhaustion,
                        # timeout): their REWARD is 0.0 but Godot still streams 1.0/event
                        # counters, so their rate panels read contrib (the value-sum
                        # series) - NOT count_series, which divides by the dict value
                        # (0.0 for retired keys: the series would never even seed).
                        # Each panel below is a pure RATE-per-episode chart.
                        #   whiff_rate      - the attack-spam watch (whiffs cost only stamina)
                        #   exhaustions     - the self-stun watch (the mid-brawl stall suspect)
                        #   perfect_blocks - PERFECT blocks only (catches within the
                        #                     0.32 s window; ordinary blocks do not fire
                        #                     the counter). The keep-blocking-with-no-price
                        #                     dataset. Renamed from perfect_parries in m18
                        #                     (the mechanic is a block-catch, not a deflection).
                        #   deaths          - the survival-pressure watch (penalties are 0;
                        #                     dying is only instrumentally bad)
                        #   hits_taken      - the survival-pressure companion (HP volume is
                        #                     recoverable as rate x per-level NPC damage)
                        # NOTE: these keys sit in the Godot dict at 0.0, so sums[whiff] etc.
                        # carry ONLY counter traffic - exactly the rate we want to chart.
                        for m14_key, m14_panel in [
                            ("whiff", "counts_MA/whiff_rate"),
                            ("exhaustions", "counts_MA/agent_exhaustions"),
                            ("perfect_block", "counts_MA/perfect_blocks"),
                            ("lost_life", "counts_MA/deaths"),
                            ("player_hits_taken", "counts_MA/hits_taken"),
                        ]:
                            if m14_key in contrib:
                                payload[m14_panel] = contrib[m14_key].mean(moving_avg_window_size_wandb)
                        # The three skill charts:
                        #   counts_MA/perfect_backstab - THE mission-progress chart: genuine
                        #     one-hit backstab KILLS (crit killing blows; facing_dot > 0.5
                        #     means >= 121 dmg = always lethal on <= 100 HP). Zero-pure
                        #     until the agent truly backstabs (the "backstab king" metric).
                        #     count_series works here: the dict value is 1.0 (counter key).
                        #   skill/damage_per_hit_MA - REAL damage per landed hit:
                        #     enemy_damage (value counter) / enemy_hits. LEVEL-INDEPENDENT
                        #     (base damage constant at every level; only the alignment
                        #     scales it): ~20 = pure frontal, 50+ = acting on the
                        #     dot-product gradient, 150 = full backstabs.
                        #   skill/combo_reward_per_hit_MA - dense reward per landed hit:
                        #     enemy_lost_hp (contrib) / enemy_hits. Composite gradient+combo
                        #     readout (level-independent from L4 up; below that one-shot
                        #     fracs inflate it - read per level). Rising while
                        #     damage_per_hit stays flat = the agent is timing hits into
                        #     stunned windows (the x4 combo).
                        if "deadly_backstab" in count_series:
                            payload["counts_MA/perfect_backstab"] = count_series["deadly_backstab"].mean(moving_avg_window_size_wandb)
                        if "enemy_hits" in count_series:
                            _m16_hits_ma = count_series["enemy_hits"].mean(moving_avg_window_size_wandb)
                            if _m16_hits_ma > 0.0:
                                if "enemy_damage" in contrib:
                                    payload["skill/damage_per_hit_MA"] = contrib["enemy_damage"].mean(moving_avg_window_size_wandb) / (_m16_hits_ma + HIT_CREDIBILITY_K)
                                if "enemy_lost_hp" in contrib:
                                    payload["skill/combo_reward_per_hit_MA"] = contrib["enemy_lost_hp"].mean(moving_avg_window_size_wandb) / (_m16_hits_ma + HIT_CREDIBILITY_K)
                        payload["utility/episode_length_MA"] = episode_length_series.mean(moving_avg_window_size_wandb)
                        if "player_lost_hp" in contrib:
                            payload["utility/player_lost_hp_MA"] = contrib["player_lost_hp"].mean(moving_avg_window_size_wandb)
                        payload["utility/timeout_MA"] = outcome_avg["timeout"].mean(moving_avg_window_size_wandb)
                        # Behavior composition + optimizer health. actions/<name> = share
                        # of the last ACTION_WINDOW decisions (they sum to 1.0; kept
                        # WITHOUT _MA - a trailing-window share, exact per window, not
                        # the MovingAverage machinery). td_loss/mean_q per the series'
                        # comments.
                        if len(action_window) > 0:
                            n_tot = len(action_window)
                            # Iterate in importance order so the first-seen panel
                            # order leads with attack/punch/block.
                            for i in ACTION_IMPORTANCE:
                                payload["actions/" + ACTION_NAMES[i]] = action_counts[i] / n_tot
                        # Optimizer diagnostics under utility/ with the rest of the
                        # run-debug panels, plus the two entropy-equivalents
                        # (q_spread + epsilon).
                        payload["utility/td_loss_MA"] = td_loss_series.mean(moving_avg_window_size_wandb)
                        payload["utility/mean_q_MA"] = q_mean_series.mean(moving_avg_window_size_wandb)
                        payload["utility/q_spread_MA"] = q_spread_series.mean(moving_avg_window_size_wandb)
                        # epsilon-greedy exploration rate (raw scalar, no window) - the
                        # third entropy-equivalent: how much behavior is still forced
                        # random. Falls monotonically by schedule.
                        payload["utility/epsilon"] = float(agent.epsilon.eps)
                        wandb.log(payload, step=steps)
                        steps_last_wandb_log = steps

            # On the slower cadence (NOT per episode - that would be tens of thousands of rows
            # and chart objects): append a CSV row and refresh the reward snapshot bar.
            # Same guard as the report block below, which demonstrably runs (the charts reach the
            # end of every run). The old guard also required `contrib` to be non-empty, which is
            # why this block never fired at all - the CSV it wrote was always 0 bytes
            # (empty-guard bug: this block silently never fired until both guards
            # were corrected).
            if args.track and len(scores) > 0 and steps >= next_snapshot_at:
                next_snapshot_at = steps + 42_000
                keys = sorted(contrib.keys())
                # Count columns: every key with a non-zero FIXED dict value
                # (division-recoverable) except the computed-value keys. Derived from
                # experiment_rewards - the same source that seeded contrib - so header and row
                # always agree even if a key has not fired yet.
                count_keys = [k for k in keys
                              if k not in COUNT_SKIP_KEYS
                              and abs(float((experiment_rewards or {}).get(k, 0.0))) > 0.0]
                # m9 combat stats deltas (see last_combat_totals' init comment): fleet
                # totals for this CSV window, derived from the lifetime counters.
                combat_cur = {"npc_attacks": 0.0, "npc_misses": 0.0, "npc_miss_dist_sum": 0.0,
                              "agent_attacks": 0.0, "agent_misses": 0.0, "agent_miss_dist_sum": 0.0}
                for cs in (info.get("combat_stats", []) if info else []):
                    if isinstance(cs, dict):
                        for k in combat_cur:
                            combat_cur[k] += float(cs.get(k, 0.0))
                if last_combat_totals:
                    d_npc_att = combat_cur["npc_attacks"] - last_combat_totals.get("npc_attacks", 0.0)
                    d_npc_miss = combat_cur["npc_misses"] - last_combat_totals.get("npc_misses", 0.0)
                    d_npc_dist = combat_cur["npc_miss_dist_sum"] - last_combat_totals.get("npc_miss_dist_sum", 0.0)
                    d_ag_att = combat_cur["agent_attacks"] - last_combat_totals.get("agent_attacks", 0.0)
                    d_ag_miss = combat_cur["agent_misses"] - last_combat_totals.get("agent_misses", 0.0)
                    d_ag_dist = combat_cur["agent_miss_dist_sum"] - last_combat_totals.get("agent_miss_dist_sum", 0.0)
                else:
                    d_npc_att = d_npc_miss = d_npc_dist = 0.0
                    d_ag_att = d_ag_miss = d_ag_dist = 0.0
                combat_row = [
                    "%.4f" % d_npc_att,
                    "%.4f" % (100.0 * d_npc_miss / d_npc_att) if d_npc_att > 0 else "0.0000",
                    "%.4f" % (d_npc_dist / d_npc_miss) if d_npc_miss > 0 else "0.0000",
                    "%.4f" % d_ag_att,
                    "%.4f" % (100.0 * d_ag_miss / d_ag_att) if d_ag_att > 0 else "0.0000",
                    "%.4f" % (d_ag_dist / d_ag_miss) if d_ag_miss > 0 else "0.0000",
                ]
                last_combat_totals = combat_cur
                if not csv_header_written:
                    csv_handle.write("wall_clock,steps,level,win_loss,score,won,lost,timeout,backstab_count"
                                     + "".join("," + "mean_" + k for k in keys)
                                     + "".join("," + "count_" + k for k in count_keys)
                                     + ",episode_length"
                                     + ",timeout_episode_length"
                                     + ",npc_attacks,npc_miss_pct,npc_miss_dist"
                                     + ",agent_attacks,agent_miss_pct,agent_miss_dist"
                                     + chr(10))
                    csv_header_written = True
                means = {k: contrib[k].mean(moving_avg_window_size_wandb) for k in keys}
                csv_handle.write(",".join(
                    [time.strftime("%Y-%m-%d %H:%M:%S"), str(int(steps)),
                     str(curriculum_lvl2_sent_counter + 1), "%.4f" % moving_win_loss_ratio,
                     "%.1f" % avg_ingame_score, str(outcome_count.get("won", 0)),
                     str(outcome_count.get("lost", 0)), str(outcome_count.get("timeout", 0)),
                     "%.4f" % backstab_count_series.mean(moving_avg_window_size_wandb)]
                    + ["%.4f" % means[k] for k in keys]
                    + ["%.4f" % count_series[k].mean(moving_avg_window_size_wandb) for k in count_keys]
                    + ["%.4f" % episode_length_series.mean(moving_avg_window_size_wandb)]
                    + ["%.4f" % timeout_episode_length_series.mean(moving_avg_window_size_wandb)]
                    + combat_row) + chr(10))
                csv_handle.flush()
                # Nothing is logged to wandb here on purpose: the reward snapshot went
                # wandb.plot.bar (fixed white Vega box) -> growing
                # wandb.Table (blocking artifact publish) -> reward_snapshot/<key> scalars
                # (nine panels, disliked) -> REMOVED. The same numbers still live in
                # run_metrics.csv (wandb.save, policy="live") and the two keys that matter
                # have their own contrib/ line panels.
                # No wandb.Table on purpose: every Table in a wandb.log becomes an
                # artifact publish, and that publish synchronously reads run.step(),
                # which can block the training loop in handle.wait_or(timeout=30) for
                # minutes. The table's numbers are already carried by run_metrics.csv
                # (wandb.save policy="live") and by the reward_snapshot/* scalars, so a
                # table panel would duplicate data at the cost of a hot-loop stall.

            if steps >= next_report_at and len(scores) > 0:
                next_report_at = steps + 42_000
                # These three are the CMD (50-game) window, in dedicated _cmd
                # variables. They must NEVER overwrite moving_win_loss_ratio /
                # avg_ingame_score (shared with the escalation gate) or the gate
                # would read the hot-streak 50-game value instead of its designed
                # 200-game window.
                avg_score_cmd = scores.mean(moving_avg_window_size_cmd)
                moving_win_loss_ratio_cmd = won_lost_list.mean(moving_avg_window_size_cmd)
                avg_ingame_score_cmd = ingame_score_list.mean(moving_avg_window_size_cmd)
                # avg_score / avg_ingame_score stay the 200-game episode-block
                # values, authoritative for the score-leg gate
                # and the CSV score column. The monitor print below names the 50-game _cmd
                # values explicitly, so no window ever overwrites another's variable again.
                # ticks/s: physics ticks per wall-clock second, measured inside Godot (Sync
                # counts _physics_process calls over a 1 s window). Ticks stop while the tree is
                # paused for Python, but the wall clock keeps running, so the Python wait IS in
                # this number: it is "sim ticks achieved per wall-clock second", not the raw
                # capability of the sim.
                ticks_per_s = ticks_window_sum / max(ticks_window_n, 1)
                # FPS: rendered frames per second (Godot's Engine.get_frames_per_second()).
                # Independent of ticks/s, so the ratio is the diagnostic: Godot runs at most
                # Engine.max_physics_steps_per_frame (default 8) physics ticks per rendered frame, so
                # ticks/s ~= 8 x FPS means the physics is capped by the render rate and the RENDERER
                # is the wall. A high FPS with a low ticks/s points the other way.
                frames_per_s = fps_window_sum / max(fps_window_n, 1)
                # decisions/s: policy steps per second PER AGENT that this loop achieved, so it
                # includes waiting for Godot, the forward pass and the gradient step.
                # Relationship: decisions/s ~= ticks/s / action_repeat, because one policy step
                # consumes `action_repeat` physics ticks.
                decisions_per_s = (steps - last_steps) / (time.time() - last_time) / num_envs
                print()
                print(
                    f"BTR avg score {avg_score_cmd:.2f} || "
                    f"avg ingame points {avg_ingame_score_cmd:.0f} || "
                    f"games={episodes} || "
                    f"total_timesteps {steps:_} || "
                    f"Win/Loss ratio {moving_win_loss_ratio_cmd:.2f} || "
                    f"ticks/s {ticks_per_s:.1f} (wall clock, incl. Python wait) || "
                    f"FPS {frames_per_s}",
                    flush=True
                )
                if loop_window_n > 0:
                    # window_wall must be taken BEFORE last_time is reset below.
                    window_wall = time.time() - last_time
                    env_ms = 1000.0 * env_step_time_sum / loop_window_n
                    learn_ms = 1000.0 * learn_time_sum / loop_window_n
                    act_ms = 1000.0 * act_time_sum / loop_window_n
                    other_ms = max(0.0, 1000.0 * window_wall / loop_window_n - env_ms - learn_ms - act_ms)
                    print(f"loop ms/exchange: env_step={env_ms:.0f} learn={learn_ms:.0f} "
                          f"act={act_ms:.0f} other={other_ms:.0f} (window n={loop_window_n})")
                    env_step_time_sum = 0.0
                    learn_time_sum = 0.0
                    act_time_sum = 0.0
                    loop_window_n = 0

                last_steps = steps
                last_time = time.time()
                ticks_window_sum = 0.0
                ticks_window_n = 0
                fps_window_sum = 0.0
                fps_window_n = 0

                monitor.update(global_step=steps, decisions_per_s=decisions_per_s, ticks_per_s=ticks_per_s)

            # One escalation per level, using that level's own gates. current_level runs
            # 1..24 and each has an entry, so the ladder walks 1 -> 2 -> ... -> 25 and
            # stops there (m18: 25-level capability curriculum, terminal ungated).
            current_level = curriculum_lvl2_sent_counter + 1
            games_on_this_level = episodes - curriculum_episodes_at_escalation
            if (include_curriculum_learning and current_level in curriculum_gates
                    and games_on_this_level >= moving_avg_window_size_wandb):
                win_gate, score_gate = curriculum_gates[current_level]
                # 200-game window only (the values the episode block maintains) - the
                # _cmd 50-game values must never gate the ladder.
                win_leg = moving_win_loss_ratio >= win_gate
                score_leg = avg_ingame_score >= score_gate
                if win_leg or score_leg:
                    next_level = current_level + 1
                    # The gate is an OR, so the log records WHICH leg fired and how close the
                    # other one was - that is the dataset for tuning the gates honestly later.
                    snapshot = {
                        "level_from": current_level,
                        "level_to": next_level,
                        "win_loss": round(float(moving_win_loss_ratio), 4),
                        "win_loss_gate": win_gate,
                        "win_loss_met": bool(win_leg),
                        "score": round(float(avg_ingame_score), 1),
                        "score_gate": score_gate,
                        "score_met": bool(score_leg),
                        "fired_by": "win_loss" if win_leg else "score",
                        "steps": int(steps),
                        "wall_clock": time.strftime("%Y-%m-%d %H:%M:%S"),
                    }
                    print("============= Trigger Curriculum Learning =============")
                    print("CURRICULUM ESCALATION " + str(snapshot))
                    env.set_curriculum(next_level,
                                       [1, 2, 3],
                                       ["placeholder_1", "placeholder_2", "placeholder_3"])
                    curriculum_lvl2_sent_counter += 1
                    curriculum_episodes_at_escalation = episodes

            # --- BATCH 3a: periodic checkpoint save every 250k steps (only when tracking) ---
            # next_at pattern (not modulo): fires exactly every 250k steps regardless of how
            # large the per-iteration step increment is. The old `steps % 250_000 < num_envs`
            # only fired when steps landed exactly on a 250k multiple, which silently depended
            # on the increment being exactly num_envs.
            if args.track and steps >= next_checkpoint_at:
                next_checkpoint_at = steps + 250_000
                ckpt_path = "checkpoint.pth"
                agent.save_checkpoint(ckpt_path, steps, wandb_run_id=wandb.run.id)
                print(f"[CHECKPOINT] Saved at step {steps:_}")
                # Policy snapshot alongside the checkpoint. Local-only by design:
                # repeated wandb uploads of a ~30 MB binary would reach the GB range
                # on long cloud runs. The file lives wherever the run runs - the run
                # dir locally, the pod volume on RunPod - and wandb only ever
                # receives the one-shot exit/crash copy below. Export runs on a CPU copy
                # (~8 s every 250k steps); a failure here must never interrupt training.
                try:
                    export_policy_onnx(agent, onnx_path)
                    print("[ONNX] policy exported at step %s (%.1f KB) - local: %s"
                          % (f"{steps:_}", os.path.getsize(onnx_path) / 1024, onnx_path))
                except Exception as e:
                    print("[ONNX] export failed at step %s (training continues): %s" % (f"{steps:_}", e))

            # Evaluation
            if steps >= next_eval or steps >= n_steps:

                # save all models here
                if save_outputs:
                    print("Saving Model...")
                    agent.save_model()

                    fname = agent_name + "Experiment.npy"
                    np.save(fname, np.array(scores_temp))

                if len(scores_temp) < window:
                    print(f"Not enough episodes for a window size of {window}, reducing to {len(scores_temp)}")
                    window = len(scores_temp)

                current_eval += 1
                next_eval += eval_every

        # --- BATCH 3a: clean completion save (inside try, after while loop exits normally) ---
        if args.track:
            ckpt_path = "checkpoint.pth"
            agent.save_checkpoint(ckpt_path, steps, wandb_run_id=wandb.run.id)
            wandb.save(ckpt_path, policy="now")
            try:
                export_policy_onnx(agent, onnx_path)
                wandb.save(onnx_path, policy="now")  # live sync may not flush at exit - make the final state explicit
                print("[ONNX] final policy exported and uploaded to wandb.")
            except Exception as e:
                print("[ONNX] final export failed (the checkpoint upload is unaffected): %s" % e)
            print("[CHECKPOINT] Training complete. Final checkpoint saved and uploaded to wandb.")
        else:
            print("Training complete. (track=False, checkpoint not saved)")

        # wait for our evaluations to finish before we quit the program
        for process in processes:
            process.join()
        print("Evaluations finished, job completed successfully!")

    except KeyboardInterrupt:
        # Shield FIRST, then save, then print: a console Ctrl+C on Windows reaches
        # every attached process at once - the still-pending interrupt must not kill
        # this handler mid-save.
        _shield_sigint()
        if args.track:
            agent.save_checkpoint("checkpoint.pth", steps, wandb_run_id=wandb.run.id)
            wandb.save("checkpoint.pth", policy="now")
            print(f"[CHECKPOINT] Interrupted! Checkpoint saved and uploaded to wandb at step {steps:_}.")
            # Manual stop gets the same one-shot ONNX upload as exit/crash
            # (Ctrl+C is the most common way a run ends).
            try:
                export_policy_onnx(agent, onnx_path)
                wandb.save(onnx_path, policy="now")
                print("[ONNX] policy exported and uploaded to wandb.")
            except Exception as onnx_err:
                print("[ONNX] export on interrupt failed (checkpoint is fine): %s" % onnx_err)
            # NOTE: this try/except block is DUPLICATED (the identical block above
            # already exports + uploads the ONNX) - the second export is a harmless
            # overwrite. Left as-is; collapse into one on the next edit of this handler.
            try:
                export_policy_onnx(agent, onnx_path)
                wandb.save(onnx_path, policy="now")
                print("[ONNX] policy exported and uploaded to wandb.")
            except Exception as onnx_err:
                print("[ONNX] export on interrupt failed (checkpoint is fine): %s" % onnx_err)
        else:
            print("Interrupted! (track=False, checkpoint not saved)")

    except Exception:
        # Hard crash (OOM, python error, wandb blowup...): save the last state so the run
        # stays resumable, then re-raise so the crash stays visible in the log.
        # Note: closing the console window / killing the process cannot be caught - the
        # periodic 250k save above is the safety net for that case.
        # Shield FIRST: a queued second interrupt can land on this handler's first
        # print and kill the save before anything is uploaded - a further Ctrl+C
        # during the save is a no-op.
        _shield_sigint()
        if args.track:
            print("Crashed! Saving checkpoint before exit...", flush=True)
            try:
                agent.save_checkpoint("checkpoint.pth", steps, wandb_run_id=wandb.run.id)
                wandb.save("checkpoint.pth", policy="now")
                print(f"[CHECKPOINT] Crash checkpoint saved at step {steps:_}.")
                try:
                    export_policy_onnx(agent, onnx_path)
                    wandb.save(onnx_path, policy="now")
                    print("[ONNX] crash policy exported and uploaded to wandb.")
                except Exception as onnx_err:
                    print("[ONNX] crash export failed (checkpoint is fine): %s" % onnx_err)
            except Exception as save_err:
                print(f"[CHECKPOINT] Could not save crash checkpoint: {save_err}")
        raise

    finally:
        env.close()
        if args.track:
            wandb.finish()


if __name__ == '__main__':
    import wandb

    main()

