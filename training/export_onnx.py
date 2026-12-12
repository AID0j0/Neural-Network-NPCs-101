"""Export a trained BTR policy to ONNX, for in-engine inference via the godot-onnx-loader addon.

Graph contract (shared with GRLA's C# ONNX mode, so one file works with either runtime --
see ziva_mds/onnx_plan.md, decisions B4/B7 and section 7.3):

    inputs : obs (batch, 4*84*84) float32     # 4 frames of 84x84, channel-first, values 0..255
             state_ins (batch,) float32       # dummy passthrough (BTR's net is feed-forward)
    outputs: output (batch, n_actions)        # Q-values from qvals() = mean over the IQN taus
             state_outs (batch,)              # dummy passthrough

Three traps this script avoids on purpose:
  * noisy layers: their epsilons would be baked in as one random sample -> disable_noise()
  * forward() calls torch.rand() inside calc_cos() -> unusable; qvals() is what choose_action uses
  * spectral-norm parametrizations trace aten::vdot, which ONNX cannot represent -> the effective
    weights are materialised with remove_parametrizations(..., leave_parametrized=True), which
    snapshots the current normalised weight. The numeric check below compares against a reference
    taken BEFORE that step, so a bad materialisation cannot slip through.

Usage:
    python export_onnx.py --model m1/BTR_AshenArena2000M/BTR_AshenArena2000M_10M.model \
                          --out ../AA_AI/models/m1_10M.onnx
    python export_onnx.py --checkpoint m1/BTR_AshenArena2000M/checkpoint.pth --out ...

Net hyper-parameters default to BTR's CLI defaults, which is what the m1 run used
(model_size 2, linear_size 512, ncos 64, taus 8, layer_norm 0, maxpool_size 6, spectral 1).
"""
import argparse
import math
import os
import sys

import numpy as np
import torch
import torch.nn as nn
from torch.nn.utils import parametrize

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import BTR_2_1 as btr  # safe: the whole trainer is behind __name__ == "__main__"


class OnnxPolicy(nn.Module):
    """Adapts the trained net to the shared graph signature (flat obs in, Q-values out)."""

    def __init__(self, net: nn.Module, framestack: int, imagex: int, imagey: int):
        super().__init__()
        self.net = net
        self.framestack = framestack
        self.imagex = imagex
        self.imagey = imagey

    def forward(self, obs: torch.Tensor, state_ins: torch.Tensor):
        x = obs.view(obs.shape[0], self.framestack, self.imagex, self.imagey)
        return self.net.qvals(x), state_ins


def build_net(args, device) -> nn.Module:
    net = btr.create_network([args.framestack, 84, 84], args.n_actions, bool(args.spectral), device,
                             args.model_size, args.maxpool_size, args.linear_size, args.taus,
                             args.ncos, layer_norm=bool(args.layer_norm))
    net.eval()
    # NOTE: do NOT disable_noise here. The epsilon zeroing MUST run AFTER the weights
    # load: state_dict() includes the noisy-net buffers (weight_epsilon/bias_epsilon),
    # so load_state_dict() would clobber any zeroing done before it with the
    # training net's CURRENT RANDOM DRAW - every export would bake in a fresh
    # exploration-noise sample instead of the deterministic mean policy.
    return net


def load_weights(net: nn.Module, path: str) -> dict:
    """Load weights strictly. Returns checkpoint metadata for the probe stamp
    (steps / grad_steps / wandb_run_id when loading a .pth, {} for raw .model files)."""
    obj = torch.load(path, map_location="cpu")
    meta: dict = {}
    if isinstance(obj, dict) and "model_state_dict" in obj:
        sd = obj["model_state_dict"]
        meta = {"steps": obj.get("steps"), "grad_steps": obj.get("grad_steps"),
                "wandb_run_id": obj.get("wandb_run_id")}
        print("  checkpoint: steps=%s grad_steps=%s wandb_run_id=%s"
              % (obj.get("steps"), obj.get("grad_steps"), obj.get("wandb_run_id")))
    else:
        sd = obj
    net.load_state_dict(sd)          # strict on purpose: a mismatch must fail loudly
    # AFTER the load (see build_net's note): now zero the noisy epsilons so the export
    # is the deterministic mean policy (mu), not a frozen random draw of it.
    for m in net.modules():
        if hasattr(m, "disable_noise"):
            m.disable_noise()
    print("  weights loaded: %d tensors (noisy epsilons zeroed)" % len(sd))
    return meta


def materialize_spectral(net: nn.Module) -> int:
    """Replace each spectral-norm parametrization with its current effective weight."""
    n = 0
    for module in net.modules():
        p = getattr(module, "parametrizations", None)
        if p is not None and hasattr(p, "weight"):
            parametrize.remove_parametrizations(module, "weight", leave_parametrized=True)
            n += 1
    return n


class StaticAdaptiveMaxPool2d(nn.Module):
    """`adaptive_max_pool2d` with the window geometry resolved for a fixed input size.

    Neither ONNX exporter can represent torch's adaptive pooling (no ONNX function and no
    registered decomposition), and the net uses it to *upsample* the conv features to 6x6, so a
    plain MaxPool2d cannot stand in. The equivalent is traced with static windows instead, using
    torch's own rule: start = floor(i * in / out), end = ceil((i + 1) * in / out).
    """

    def __init__(self, out_h: int, out_w: int, in_h: int, in_w: int):
        super().__init__()

        def windows(inp: int, out: int):
            return [(int(math.floor(i * inp / out)), int(math.ceil((i + 1) * inp / out)))
                    for i in range(out)]

        self.hs = windows(in_h, out_h)
        self.ws = windows(in_w, out_w)
        print("    static pool %dx%d -> %dx%d windows: %s x %s"
              % (in_h, in_w, out_h, out_w, self.hs, self.ws))

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        rows = []
        for (h0, h1) in self.hs:
            cols = [x[:, :, h0:h1, w0:w1].amax(dim=(2, 3), keepdim=True) for (w0, w1) in self.ws]
            rows.append(torch.cat(cols, dim=3))
        return torch.cat(rows, dim=2)


def make_pool_exportable(net: nn.Module, framestack: int) -> int:
    """Swap every AdaptiveMaxPool2d for the static-window equivalent, in place."""
    replaced = 0
    for name, module in list(net.named_modules()):
        if not isinstance(module, torch.nn.AdaptiveMaxPool2d):
            continue
        shape = {}

        def grab(_m, inp, _o, s=shape):
            s["in"] = tuple(inp[0].shape[-2:])

        handle = module.register_forward_hook(grab)
        with torch.no_grad():
            net.qvals(torch.zeros(1, framestack, 84, 84))
        handle.remove()
        in_h, in_w = shape["in"]
        out_h, out_w = module.output_size
        parent_path, _, leaf = name.rpartition(".")
        parent = net.get_submodule(parent_path) if parent_path else net
        new = StaticAdaptiveMaxPool2d(out_h, out_w, in_h, in_w)
        if leaf.isdigit():
            parent[int(leaf)] = new
        else:
            setattr(parent, leaf, new)
        replaced += 1
    return replaced


def freeze_taus(net: nn.Module, num_tau: int) -> None:
    """Replace calc_cos()'s torch.rand() tau sampling with a fixed midpoint grid.

    qvals() -> forward() -> calc_cos() draws `taus = torch.rand(...)` on every call, so the net is
    *stochastic* even in eval mode: two calls disagree, and a traced ONNX graph freezes whichever
    sample it happened to draw. IQN evaluation is defined with a fixed quantile grid instead, which
    is both deterministic and the intended evaluation of the policy -- so the export uses it (the
    trainer is untouched; this only affects the exported graph).
    """
    grid = ((torch.arange(num_tau, dtype=torch.float32) + 0.5) / num_tau).view(1, num_tau, 1)

    def calc_cos(batch_size: int, n_tau=None):
        taus = grid.expand(batch_size, -1, -1)
        return torch.cos(taus * net.pis), taus

    net.calc_cos = calc_cos


def make_probe(args):
    """A fixed input in the real observation range (uint8 0..255), so checks are reproducible."""
    rng = np.random.RandomState(0)
    flat = rng.randint(0, 256, size=(1, args.framestack * 84 * 84), dtype=np.uint8).astype(np.float32)
    st = np.zeros(1, dtype=np.float32)
    return flat, st


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", type=str, default=None, help="raw state_dict (.model)")
    ap.add_argument("--checkpoint", type=str, default=None, help="resumable checkpoint (.pth)")
    ap.add_argument("--out", type=str, required=True)
    ap.add_argument("--n_actions", type=int, default=10)
    ap.add_argument("--framestack", type=int, default=4)
    ap.add_argument("--model_size", type=float, default=2)
    ap.add_argument("--maxpool_size", type=int, default=6)
    ap.add_argument("--linear_size", type=int, default=512)
    ap.add_argument("--taus", type=int, default=8)
    ap.add_argument("--ncos", type=int, default=64)
    ap.add_argument("--spectral", type=int, default=1)
    ap.add_argument("--layer_norm", type=int, default=0)
    ap.add_argument("--opset", type=int, default=15)
    ap.add_argument("--legacy", action="store_true",
                    help="use the deprecated TorchScript exporter instead: about a third the file size and a dynamic batch axis, but torch is removing this path")
    args = ap.parse_args()
    if not (args.model or args.checkpoint):
        ap.error("give --model or --checkpoint")

    print("building net (model_size=%s, spectral=%s, ncos=%s, taus=%s)"
          % (args.model_size, bool(args.spectral), args.ncos, args.taus))
    net = build_net(args, torch.device("cpu"))
    ck_meta = load_weights(net, args.model or args.checkpoint)

    policy = OnnxPolicy(net, args.framestack, 84, 84).eval()
    freeze_taus(net, args.taus)
    print("  taus frozen to the midpoint grid (deterministic eval)")
    flat, st = make_probe(args)
    with torch.no_grad():
        ref, _ = policy(torch.from_numpy(flat), torch.from_numpy(st))
    print("  reference (torch, before materialising): argmax=%d q=%s"
          % (int(ref.numpy().argmax()), np.array2string(ref.numpy()[0], precision=4)))

    n = materialize_spectral(net)
    print("  materialised %d spectral-norm parametrisations" % n)

    n_pool = make_pool_exportable(net, args.framestack)
    print("  made %d adaptive-pool module(s) exportable" % n_pool)

    shapes = {"obs": {0: "batch"}, "state_ins": {0: "batch"},
              "output": {0: "batch"}, "state_outs": {0: "batch"}}
    if not args.legacy:
        # Modern exporter. external_data=False is mandatory: the default writes the
        # weights to a sibling .onnx.data file, and the addon's bundled ORT fails
        # to load that.
        # NOTE: with dynamo=True the input_names are ADVISORY — the real
        # port names come from OnnxPolicy.forward's signature. An older payload copy whose
        # forward param was named "state_outs" produced files with a differently-named state
        # port (cloud policy_latest.onnx) than this version's "state_ins". The Godot brain
        # binds the port BY DESCRIPTOR at load, so both families work — but keep the port
        # [1]-shaped and second, or the brain's dynamic binding must change too.
        torch.onnx.export(
            policy, (torch.from_numpy(flat), torch.from_numpy(st)), args.out,
            input_names=["obs", "state_ins"], output_names=["output", "state_outs"],
            opset_version=max(args.opset, 18), dynamo=True, external_data=False)
    else:
        torch.onnx.export(
            policy, (torch.from_numpy(flat), torch.from_numpy(st)), args.out,
            input_names=["obs", "state_ins"], output_names=["output", "state_outs"],
            opset_version=args.opset, dynamo=False, dynamic_axes=shapes)
    print("  exported: %s (%.1f KB)" % (args.out, os.path.getsize(args.out) / 1024))

    flat.tofile(os.path.splitext(args.out)[0] + ".probe.f32")
    import json, datetime
    # Identity card: the probe names
    # WHERE the weights came from, so "which policy is this file?" is answered without
    # loading anything.
    json.dump({"argmax": int(ref.numpy().argmax()),
               "q": [round(float(v), 6) for v in ref.numpy()[0]],
               "meta": {"source": args.model or args.checkpoint,
                        "exported": datetime.date.today().isoformat(),
                        "arch": {"framestack": args.framestack, "n_actions": args.n_actions,
                                 "model_size": args.model_size, "spectral": bool(args.spectral),
                                 "taus": args.taus, "ncos": args.ncos, "layer_norm": bool(args.layer_norm)},
                        **ck_meta}},
              open(os.path.splitext(args.out)[0] + ".probe.json", "w"), indent=1)
    print("  probe written: %s.probe.f32 / .probe.json" % os.path.splitext(args.out)[0])

    import onnxruntime as ort
    sess = ort.InferenceSession(args.out, providers=["CPUExecutionProvider"])
    got, st_out = sess.run(None, {"obs": flat, "state_ins": st})
    delta = float(np.abs(ref.numpy() - got).max())
    arg_ref = int(ref.numpy().argmax())
    arg_onnx = int(got.argmax())
    # Tolerance is RELATIVE (1e-6 x max|q|): float32's finest representable
    # difference at magnitude q is one ULP = q x ~1.2e-7, and torch vs ONNX
    # run the same math in a different op order, so an equivalent result can
    # differ by a couple of ULPs. Scaling the limit with the q-magnitude keeps
    # the check exactly as strict as the original absolute 1e-6 was at q~1
    # (healthy exports there measure ~1e-8) while late-run nets (q~12, one
    # ULP alone ~1e-6) are not flagged for unavoidable rounding. A REAL
    # mistake (wrong weights, bad materialisation) moves q by ~0.1+ - orders
    # above either limit.
    delta_limit: float = 1e-6 * max(1.0, float(np.abs(ref.numpy()).max()))
    print("  torch(before) vs onnx: max|delta| = %.3e (limit %.3e)   %s"
          % (delta, delta_limit, "OK" if delta < delta_limit else "MISMATCH"))
    print("  argmax torch=%d onnx=%d | actions=%d | state_outs=%s | batch axis=%s"
          % (arg_ref, arg_onnx, args.n_actions, st_out,
             [i.shape for i in sess.get_inputs()]))

    # HARD CHECKS. These used to be prints only: a MISMATCH still left the script
    # exiting 0, and the argmax was never compared at all - so a broken export could pass
    # unnoticed. Any of them now aborts with a non-zero exit code.
    #   1. q-values: the tolerance is RELATIVE, 1e-6 x max|q| (see the delta_limit note
    #      above): ULP rounding scales with magnitude, a real mistake is ~0.1+ either way.
    #   2. argmax: the action the engine would really pick must be identical.
    #   3. interface: exactly the names and shapes onnx_brain.gd binds - a silent rename or
    #      shape change must fail here, at export time, not later inside the game.
    # The output file is deliberately NOT deleted on failure, so a bad export cannot destroy a
    # good model that is already at that path; the non-zero exit code is the signal.
    problems: list = []
    if delta >= delta_limit:
        problems.append("q-values differ by %.3e (limit %.3e = 1e-6 x max|q|)" % (delta, delta_limit))
    if arg_ref != arg_onnx:
        problems.append("argmax differs: torch %d vs onnx %d" % (arg_ref, arg_onnx))
    inputs_seen = {i.name: list(i.shape) for i in sess.get_inputs()}
    expect_in = {"obs": [1, 4 * 84 * 84], "state_ins": [1]}  # 4 frames x 84x84, as the brain binds
    if inputs_seen != expect_in:
        problems.append("inputs %s != %s" % (inputs_seen, expect_in))
    outputs_seen = [list(o.shape) for o in sess.get_outputs()]
    expect_out = [[1, args.n_actions], [1]]
    if outputs_seen != expect_out:
        problems.append("outputs %s != %s" % (outputs_seen, expect_out))
    if problems:
        raise SystemExit("EXPORT CHECK FAILED:" + chr(10) + "  - " + (chr(10) + "  - ").join(problems))
    print("  export verified: q-values, argmax and graph interface all match")


if __name__ == "__main__":
    main()
