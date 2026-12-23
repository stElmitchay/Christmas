#!/usr/bin/env python3
"""
Task 05: Extensive Personal Gesture Training & Model Comparison Suite (Christmas).

Compares four candidates under identical session-grouped splits and training budgets:
  1. RuleBaseline (hand-crafted displacement + pinch + posture heuristic)
  2. BiGRU (2-layer bidirectional GRU + temporal attention pooling)
  3. LSTM (2-layer LSTM + temporal attention pooling)
  4. TCN (multi-scale dilated 1D residual ConvNet — also exported to portable JSON for Swift)

Key safeguards:
  - Strict session isolation: aborts if any sessionID appears in more than one split.
  - Feature standardization (mean/std) fit STRICTLY on train split only.
  - Augmentations (jitter, scale, ±10° 2D rotation, joint dropout, time shift) applied ONLY on train.
  - Sealed eval split is never touched unless --final-eval is explicitly passed.
  - Confidence threshold sweep on dev reports exact macro-F1 and False Activations / idle minute.
"""

from __future__ import annotations

import argparse
import copy
import hashlib
import json
import math
import time
from pathlib import Path
from typing import Dict, List, Optional, Tuple

import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F
from torch.utils.data import DataLoader, TensorDataset

CLASSES: List[str] = [
    "idle",
    "pinch_click",
    "pinch_drag",
    "right_click",
    "two_finger_scroll",
    "desktop_left",
    "desktop_right",
    "mission_control",
    "app_expose",
    "browser_back",
    "open_palm_stop",
    "thumbs_up_confirm",
]
CLASS_TO_IDX: Dict[str, int] = {name: i for i, name in enumerate(CLASSES)}
WINDOW_LEN = 30
FEAT_DIM = 69


def set_seed(seed: int) -> None:
    np.random.seed(seed)
    torch.manual_seed(seed)


def load_jsonl_sessions(data_dir: Path) -> Tuple[np.ndarray, np.ndarray, np.ndarray, np.ndarray, np.ndarray]:
    """Load anonymized 30x69 landmark sessions; reject malformed/non-finite rows."""
    xs, ys, splits, sessions, clips = [], [], [], [], []
    if not data_dir.exists():
        raise RuntimeError(f"Data directory not found: {data_dir}. Record clips in Christmas.app -> Train tab first.")
    for path in sorted(data_dir.glob("*.jsonl")):
        with path.open("r", encoding="utf-8") as fh:
            for line in fh:
                line = line.strip()
                if not line:
                    continue
                rec = json.loads(line)
                label = rec.get("label")
                split = rec.get("split")
                feats = rec.get("features")
                if label not in CLASS_TO_IDX or split not in {"train", "dev", "eval"}:
                    continue
                arr = np.asarray(feats, dtype=np.float32)
                if arr.shape != (WINDOW_LEN, FEAT_DIM) or not np.isfinite(arr).all():
                    continue
                xs.append(arr)
                ys.append(CLASS_TO_IDX[label])
                splits.append(split)
                sessions.append(str(rec.get("sessionID", path.stem)))
                clips.append(str(rec.get("clipID", f"{path.stem}-{len(xs)}")))
    if not xs:
        raise RuntimeError(f"No valid 30x69 gesture windows found in {data_dir}")
    return (
        np.stack(xs, axis=0),
        np.asarray(ys, dtype=np.int64),
        np.asarray(splits),
        np.asarray(sessions),
        np.asarray(clips),
    )


def generate_synthetic_windows(seed: int = 42, per_class_train: int = 40, per_class_dev: int = 16):
    """Seeded procedural 30x69 windows for pipeline smoke testing ONLY (never live evidence)."""
    rng = np.random.default_rng(seed)
    xs, ys, splits, sessions, clips = [], [], [], [], []

    def make_window(cls_name: str, session_bias: np.ndarray) -> np.ndarray:
        w = rng.normal(0.0, 0.09, size=(WINDOW_LEN, FEAT_DIM)).astype(np.float32)
        t = np.linspace(0.0, 1.0, WINDOW_LEN, dtype=np.float32)
        # Canonical summary slots: 63=vx, 64=vy, 65=palm_norm, 66=pinch_ratio, 67=mid_ratio, 68=angle
        w[:, 65] = 0.22 + rng.normal(0, 0.02, WINDOW_LEN)
        w[:, 66] = 0.72 + rng.normal(0, 0.07, WINDOW_LEN)
        w[:, 67] = 0.78 + rng.normal(0, 0.07, WINDOW_LEN)
        w[:, 68] = -1.55 + rng.normal(0, 0.14, WINDOW_LEN)

        if cls_name == "idle":
            w[:, 63] = rng.normal(0.0, 0.15, WINDOW_LEN)
            w[:, 64] = rng.normal(0.0, 0.15, WINDOW_LEN)
        elif cls_name == "pinch_click":
            dip = np.exp(-((t - 0.50) / 0.15) ** 2)
            w[:, 66] = 0.70 - 0.46 * dip + rng.normal(0, 0.04, WINDOW_LEN)
        elif cls_name == "pinch_drag":
            # Sustained pinch while translating smoothly
            hold = np.clip((t - 0.18) / 0.12, 0.0, 1.0) * np.clip((0.92 - t) / 0.10, 0.0, 1.0)
            w[:, 66] = 0.70 - 0.44 * hold + rng.normal(0, 0.04, WINDOW_LEN)
            w[:, 63] = rng.choice([-0.55, 0.55]) * hold + rng.normal(0, 0.08, WINDOW_LEN)
        elif cls_name == "right_click":
            dip = np.exp(-((t - 0.52) / 0.16) ** 2)
            w[:, 67] = 0.74 - 0.48 * dip + rng.normal(0, 0.04, WINDOW_LEN)
        elif cls_name == "two_finger_scroll":
            w[:, 25] -= 1.35
            w[:, 37] -= 1.35
            w[:, 49] += 0.35
            w[:, 64] = rng.choice([-0.48, 0.48]) + rng.normal(0, 0.09, WINDOW_LEN)
        elif cls_name == "desktop_left":
            w[:, 63] = 0.95 * np.sin(np.pi * t) + rng.normal(0, 0.10, WINDOW_LEN)
            w[:, 25] -= 1.2; w[:, 37] -= 1.2; w[:, 49] -= 1.1
        elif cls_name == "desktop_right":
            w[:, 63] = -0.95 * np.sin(np.pi * t) + rng.normal(0, 0.10, WINDOW_LEN)
            w[:, 25] -= 1.2; w[:, 37] -= 1.2; w[:, 49] -= 1.1
        elif cls_name == "mission_control":
            w[:, 64] = -0.95 * np.sin(np.pi * t) + rng.normal(0, 0.10, WINDOW_LEN)
            w[:, 25] -= 1.3; w[:, 37] -= 1.3; w[:, 49] -= 1.2
        elif cls_name == "app_expose":
            w[:, 64] = 0.95 * np.sin(np.pi * t) + rng.normal(0, 0.10, WINDOW_LEN)
            w[:, 25] -= 1.2; w[:, 37] -= 1.2; w[:, 49] -= 1.1
        elif cls_name == "browser_back":
            # Quick sharp leftward wrist flick with index extended only
            flick = np.exp(-((t - 0.45) / 0.14) ** 2)
            w[:, 63] = -1.35 * flick + rng.normal(0, 0.10, WINDOW_LEN)
            w[:, 25] -= 1.2; w[:, 37] += 0.35; w[:, 49] += 0.40
        elif cls_name == "open_palm_stop":
            for tip_y in (25, 37, 49, 61):
                w[:, tip_y] -= 1.5
            w[:, 63] = rng.normal(0.0, 0.05, WINDOW_LEN)
            w[:, 64] = rng.normal(0.0, 0.05, WINDOW_LEN)
            w[:, 66] = 0.95 + rng.normal(0, 0.05, WINDOW_LEN)
        elif cls_name == "thumbs_up_confirm":
            w[:, 13] -= 1.45
            for tip_y in (25, 37, 49, 61):
                w[:, tip_y] += 0.45
            w[:, 68] = -0.15 + rng.normal(0, 0.15, WINDOW_LEN)

        return (w + session_bias).astype(np.float32)

    for split_name, sess_list, count in [
        ("train", ["syn_train_1", "syn_train_2"], per_class_train),
        ("dev", ["syn_dev_1"], per_class_dev),
    ]:
        for sess in sess_list:
            bias = rng.normal(0.0, 0.03, size=(1, FEAT_DIM)).astype(np.float32)
            for cls_name in CLASSES:
                n = count // len(sess_list) if split_name == "train" else count
                if cls_name == "idle":
                    n = int(n * 1.5)
                for idx in range(n):
                    xs.append(make_window(cls_name, bias))
                    ys.append(CLASS_TO_IDX[cls_name])
                    splits.append(split_name)
                    sessions.append(sess)
                    clips.append(f"{sess}-{cls_name}-{idx}")

    return (
        np.stack(xs, axis=0),
        np.asarray(ys, dtype=np.int64),
        np.asarray(splits),
        np.asarray(sessions),
        np.asarray(clips),
    )


def rule_baseline_predict(x_raw: np.ndarray) -> np.ndarray:
    """Hand-crafted rule baseline operating on unstandardized 30x69 landmark windows."""
    preds = np.zeros(len(x_raw), dtype=np.int64)
    for i, w in enumerate(x_raw):
        pinch_frames = int((w[:, 66] < 0.38).sum())
        mid_pinch_frames = int((w[:, 67] < 0.36).sum())
        mean_vx = float(w[:, 63].mean())
        min_vx = float(w[:, 63].min())
        mean_vy = float(w[:, 64].mean())
        thumb_y = float(w[:, 13].mean())
        index_y = float(w[:, 25].mean())
        middle_y = float(w[:, 37].mean())
        ring_y = float(w[:, 49].mean())
        little_y = float(w[:, 61].mean())

        if pinch_frames >= 12:
            preds[i] = CLASS_TO_IDX["pinch_drag"]
        elif pinch_frames >= 2:
            preds[i] = CLASS_TO_IDX["pinch_click"]
        elif mid_pinch_frames >= 2:
            preds[i] = CLASS_TO_IDX["right_click"]
        elif thumb_y < -0.9 and index_y > 0.1 and middle_y > 0.1:
            preds[i] = CLASS_TO_IDX["thumbs_up_confirm"]
        elif index_y < -0.9 and middle_y < -0.9 and ring_y < -0.7 and little_y < -0.9 and abs(mean_vx) < 0.25 and abs(mean_vy) < 0.25:
            preds[i] = CLASS_TO_IDX["open_palm_stop"]
        elif min_vx < -0.9 and middle_y > 0.05 and ring_y > 0.1:
            preds[i] = CLASS_TO_IDX["browser_back"]
        elif mean_vx > 0.35 and ring_y < -0.5:
            preds[i] = CLASS_TO_IDX["desktop_left"]
        elif mean_vx < -0.35 and ring_y < -0.5:
            preds[i] = CLASS_TO_IDX["desktop_right"]
        elif mean_vy < -0.35 and ring_y < -0.5:
            preds[i] = CLASS_TO_IDX["mission_control"]
        elif mean_vy > 0.35 and ring_y < -0.5:
            preds[i] = CLASS_TO_IDX["app_expose"]
        elif index_y < -0.8 and middle_y < -0.8 and ring_y > 0.05 and abs(mean_vy) > 0.18:
            preds[i] = CLASS_TO_IDX["two_finger_scroll"]
        else:
            preds[i] = CLASS_TO_IDX["idle"]
    return preds


class TemporalAttentionPool(nn.Module):
    def __init__(self, dim: int):
        super().__init__()
        self.proj = nn.Linear(dim, 1)

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        weights = torch.softmax(self.proj(x), dim=1)
        return (x * weights).sum(dim=1)


class BiGRUClassifier(nn.Module):
    def __init__(self, in_dim: int = FEAT_DIM, hidden: int = 64, num_classes: int = len(CLASSES)):
        super().__init__()
        self.gru = nn.GRU(in_dim, hidden, num_layers=2, batch_first=True, bidirectional=True, dropout=0.2)
        self.pool = TemporalAttentionPool(hidden * 2)
        self.head = nn.Sequential(nn.LayerNorm(hidden * 2), nn.Dropout(0.2), nn.Linear(hidden * 2, num_classes))

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        out, _ = self.gru(x)
        return self.head(self.pool(out))


class LSTMClassifier(nn.Module):
    def __init__(self, in_dim: int = FEAT_DIM, hidden: int = 80, num_classes: int = len(CLASSES)):
        super().__init__()
        self.lstm = nn.LSTM(in_dim, hidden, num_layers=2, batch_first=True, dropout=0.2)
        self.pool = TemporalAttentionPool(hidden)
        self.head = nn.Sequential(nn.LayerNorm(hidden), nn.Dropout(0.2), nn.Linear(hidden, num_classes))

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        out, _ = self.lstm(x)
        return self.head(self.pool(out))


class TCNClassifier(nn.Module):
    """Multi-scale dilated 1D ConvNet (compact, fast, shift-tolerant, easy to export to Swift)."""

    def __init__(self, in_dim: int = FEAT_DIM, channels: int = 64, num_classes: int = len(CLASSES)):
        super().__init__()
        self.conv1 = nn.Conv1d(in_dim, channels, kernel_size=5, padding=2)
        self.conv2 = nn.Conv1d(channels, channels, kernel_size=5, padding=4, dilation=2)
        self.conv3 = nn.Conv1d(channels, channels, kernel_size=3, padding=4, dilation=4)
        self.drop = nn.Dropout(0.2)
        self.head = nn.Linear(channels, num_classes)

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        h = x.transpose(1, 2)  # (B, 69, 30)
        h1 = F.relu(self.conv1(h))
        h2 = F.relu(self.conv2(h1)) + h1
        h3 = F.relu(self.conv3(h2)) + h2
        pooled = h3.mean(dim=-1)
        return self.head(self.drop(pooled))


def preprocess_windows(x_raw: np.ndarray) -> np.ndarray:
    """Convert raw 30x69 windows into distance-invariant features:
    replace static camera distance (col 65: palm_norm) with frame-to-frame depth velocity d(palm)/dt
    so the model cannot memorize sitting distance from one session."""
    out = x_raw.copy()
    palm = out[:, :, 65]
    d_palm = np.zeros_like(palm)
    d_palm[:, 1:] = (palm[:, 1:] - palm[:, :-1]) * 30.0
    out[:, :, 65] = np.clip(d_palm, -3.0, 3.0)
    return out


SYMMETRIC_CLASS_IDS = {
    CLASS_TO_IDX[name]
    for name in [
        "idle", "pinch_click", "pinch_drag", "right_click",
        "two_finger_scroll", "mission_control", "app_expose",
        "open_palm_stop", "thumbs_up_confirm",
    ]
}


def augment_raw_batch(x_raw: torch.Tensor, y: torch.Tensor) -> torch.Tensor:
    """Training-only domain generalization augmentations in RAW wrist-centered coordinates
    (BEFORE z-score standardization so mirroring & rotation are geometrically exact around wrist (0,0)):
    - 50% exact horizontal mirror (left <-> right hand) on symmetric classes
    - Random 2D hand rotation (±15°) across all 21 wrist-centered (dx, dy) joints & velocity (vx, vy)
    - Mild landmark noise + scale warp + session bias drift
    - Mild temporal shift (-3..+3 frames) + random single-joint occlusion dropout."""
    b, t, d = x_raw.shape
    out = x_raw.clone()

    # 1. Exact horizontal mirror around wrist origin (0,0) on symmetric classes
    sym_mask = torch.tensor([int(lbl.item()) in SYMMETRIC_CLASS_IDS for lbl in y], device=x_raw.device)
    flip_mask = sym_mask & (torch.rand(b, device=x_raw.device) < 0.5)
    if flip_mask.any():
        out[flip_mask, :, 0:63:3] = -out[flip_mask, :, 0:63:3]
        out[flip_mask, :, 63:64] = -out[flip_mask, :, 63:64]
        # Mirror atan2(dy, dx): angle' = pi - angle (wrapped to [-pi, pi])
        ang = out[flip_mask, :, 68:69]
        mirrored = math.pi - ang
        mirrored = torch.atan2(torch.sin(mirrored), torch.cos(mirrored))
        out[flip_mask, :, 68:69] = mirrored

    # 2. Exact 2D rotation (±15°) around wrist origin (0,0)
    theta = (torch.rand(b, 1, device=x_raw.device) - 0.5) * (2.0 * math.radians(15.0))
    cos_t = torch.cos(theta).unsqueeze(-1)
    sin_t = torch.sin(theta).unsqueeze(-1)
    xs_j = out[:, :, 0:63:3]
    ys_j = out[:, :, 1:63:3]
    out[:, :, 0:63:3] = xs_j * cos_t - ys_j * sin_t
    out[:, :, 1:63:3] = xs_j * sin_t + ys_j * cos_t
    vx = out[:, :, 63:64]
    vy = out[:, :, 64:65]
    out[:, :, 63:64] = vx * cos_t - vy * sin_t
    out[:, :, 64:65] = vx * sin_t + vy * cos_t
    ang_rot = out[:, :, 68:69] + theta.unsqueeze(-1)
    out[:, :, 68:69] = torch.atan2(torch.sin(ang_rot), torch.cos(ang_rot))

    # 3. Mild scale warp on relative coords & velocities + noise
    scale = 1.0 + (torch.rand(b, 1, 1, device=x_raw.device) - 0.5) * 0.22
    out[:, :, 0:63:3] *= scale
    out[:, :, 1:63:3] *= scale
    out[:, :, 63:65] *= scale
    out = out + torch.randn_like(out) * 0.035

    # 4. Random temporal shift (-3..+3 frames)
    shift = int(torch.randint(-3, 4, (1,)).item())
    if shift != 0:
        out = torch.roll(out, shifts=shift, dims=1)

    # 5. Random single-joint occlusion dropout (18% chance per sample)
    drop_mask = torch.rand(b, device=x_raw.device) < 0.18
    if drop_mask.any():
        j = int(torch.randint(1, 21, (1,)).item())
        out[drop_mask, :, j * 3 : j * 3 + 3] = 0.0
    return out


def compute_metrics(y_true: np.ndarray, y_pred: np.ndarray) -> Dict[str, object]:
    num_classes = len(CLASSES)
    cm = np.zeros((num_classes, num_classes), dtype=int)
    for t, p in zip(y_true, y_pred):
        cm[int(t), int(p)] += 1

    f1s = []
    present_f1s = []
    for c in range(num_classes):
        tp = cm[c, c]
        fp = cm[:, c].sum() - tp
        fn = cm[c, :].sum() - tp
        denom = 2 * tp + fp + fn
        f1 = float(2 * tp / denom) if denom > 0 else 0.0
        f1s.append(f1)
        if cm[c, :].sum() > 0:
            present_f1s.append(f1)

    idle_idx = CLASS_TO_IDX["idle"]
    idle_mask = y_true == idle_idx
    idle_count = int(idle_mask.sum())
    false_acts = int((y_pred[idle_mask] != idle_idx).sum()) if idle_count > 0 else 0
    # At ~3.3 windows/sec (0.30s idle stride), 200 windows ≈ 1 idle minute
    fa_per_idle_min = (false_acts / max(1, idle_count)) * 200.0

    # Top off-diagonal confusions
    confusions = []
    for r in range(num_classes):
        for c in range(num_classes):
            if r != c and cm[r, c] > 0:
                confusions.append({"true": CLASSES[r], "pred": CLASSES[c], "count": int(cm[r, c])})
    confusions.sort(key=lambda item: item["count"], reverse=True)

    return {
        "accuracy": float((y_true == y_pred).mean()),
        "macro_f1": float(np.mean(present_f1s)) if present_f1s else 0.0,
        "per_class_f1": {CLASSES[i]: round(f1s[i], 4) for i in range(num_classes)},
        "idle_windows": idle_count,
        "idle_false_activations": false_acts,
        "false_activations_per_idle_min_est": round(fa_per_idle_min, 2),
        "top_confusions": confusions[:8],
        "confusion_matrix": cm.tolist(),
    }


def threshold_sweep(y_true: np.ndarray, probs: np.ndarray) -> List[Dict[str, object]]:
    """Sweep confidence threshold on non-idle predictions (below threshold -> abstain to idle)."""
    idle_idx = CLASS_TO_IDX["idle"]
    rows = []
    for thr in [0.50, 0.60, 0.70, 0.75, 0.80, 0.85, 0.90, 0.95]:
        top_p = probs.max(axis=1)
        top_c = probs.argmax(axis=1)
        gated = np.where((top_c != idle_idx) & (top_p < thr), idle_idx, top_c)
        m = compute_metrics(y_true, gated)
        rows.append({
            "threshold": thr,
            "macro_f1": round(float(m["macro_f1"]), 4),
            "accuracy": round(float(m["accuracy"]), 4),
            "fa_per_idle_min": m["false_activations_per_idle_min_est"],
        })
    return rows


def export_model_json(
    architecture: str,
    model: nn.Module,
    mean: np.ndarray,
    std: np.ndarray,
    recommended_threshold: float,
    out_path: Path,
) -> str:
    """Export compact model weights + train-only normalization to portable JSON for native Swift inference."""
    state = {k: v.detach().cpu().tolist() for k, v in model.state_dict().items()}
    payload = {
        "architecture": architecture,
        "window_len": WINDOW_LEN,
        "feat_dim": FEAT_DIM,
        "classes": CLASSES,
        "recommended_threshold": recommended_threshold,
        "norm_mean": mean.reshape(-1).tolist(),
        "norm_std": std.reshape(-1).tolist(),
        "weights": state,
    }
    raw = json.dumps(payload, separators=(",", ":"))
    out_path.write_text(raw, encoding="utf-8")
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()


def train_and_eval(
    name: str,
    model: nn.Module,
    x_train_proc: np.ndarray,
    y_train: np.ndarray,
    x_dev: np.ndarray,
    y_dev: np.ndarray,
    mean: np.ndarray,
    std: np.ndarray,
    epochs: int,
    device: torch.device,
) -> Tuple[Dict[str, object], nn.Module, np.ndarray]:
    model = model.to(device)
    mean_t = torch.from_numpy(mean.astype(np.float32)).to(device)
    std_t = torch.from_numpy(std.astype(np.float32)).to(device)
    # Inverse-frequency class weights + explicit idle safety boost (false triggers cost more than misses)
    counts = np.bincount(y_train, minlength=len(CLASSES)).astype(np.float32)
    weights = np.where(counts > 0, len(y_train) / (len(CLASSES) * np.maximum(counts, 1.0)), 1.0)
    weights[CLASS_TO_IDX["idle"]] *= 2.0
    weights = np.clip(weights, 0.5, 3.5)
    loss_fn = nn.CrossEntropyLoss(weight=torch.from_numpy(weights).to(device), label_smoothing=0.03)

    ds = TensorDataset(torch.from_numpy(x_train_proc.astype(np.float32)), torch.from_numpy(y_train))
    loader = DataLoader(ds, batch_size=32, shuffle=True)
    opt = torch.optim.AdamW(model.parameters(), lr=2.5e-3, weight_decay=1.5e-2)
    sched = torch.optim.lr_scheduler.CosineAnnealingLR(opt, T_max=max(1, epochs))

    dev_tensor = torch.from_numpy(x_dev).to(device)
    best_f1 = -1.0
    best_state = copy.deepcopy(model.state_dict())
    history = []

    t0 = time.perf_counter()
    for epoch in range(1, epochs + 1):
        model.train()
        loss_sum = 0.0
        steps = 0
        for bx_raw, by in loader:
            by = by.to(device)
            bx_aug = augment_raw_batch(bx_raw.to(device), by)
            bx = (bx_aug - mean_t) / std_t
            opt.zero_grad()
            loss = loss_fn(model(bx), by)
            loss.backward()
            torch.nn.utils.clip_grad_norm_(model.parameters(), 1.5)
            opt.step()
            loss_sum += float(loss.item())
            steps += 1
        sched.step()

        model.eval()
        with torch.no_grad():
            dev_preds = model(dev_tensor).argmax(dim=1).cpu().numpy()
        dev_f1 = float(compute_metrics(y_dev, dev_preds)["macro_f1"])
        history.append({"epoch": epoch, "train_loss": round(loss_sum / max(1, steps), 4), "dev_macro_f1": round(dev_f1, 4)})
        if dev_f1 >= best_f1:
            best_f1 = dev_f1
            best_state = copy.deepcopy(model.state_dict())

    train_sec = time.perf_counter() - t0
    model.load_state_dict(best_state)
    model.eval()
    with torch.no_grad():
        t_inf0 = time.perf_counter()
        logits = model(dev_tensor)
        if device.type == "mps":
            torch.mps.synchronize()
        inf_ms = ((time.perf_counter() - t_inf0) * 1000.0) / max(1, len(x_dev))
        probs = torch.softmax(logits, dim=1).cpu().numpy()
        preds = probs.argmax(axis=1)

    metrics = compute_metrics(y_dev, preds)
    metrics["model"] = name
    metrics["params"] = sum(p.numel() for p in model.parameters())
    metrics["train_seconds"] = round(train_sec, 3)
    metrics["latency_ms_per_window"] = round(inf_ms, 4)
    metrics["threshold_sweep"] = threshold_sweep(y_dev, probs)
    metrics["history_tail"] = history[-5:]
    return metrics, model, probs


def main() -> None:
    parser = argparse.ArgumentParser(description="Task 05 Extensive Gesture Model Trainer")
    parser.add_argument("--data-dir", type=Path, default=Path("studio/data/gestures"))
    parser.add_argument("--runs-dir", type=Path, default=Path("studio/runs"))
    parser.add_argument("--epochs", type=int, default=45)
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument("--synthetic-smoke", action="store_true", help="Seeded synthetic pipeline check ONLY (not live accuracy)")
    parser.add_argument("--allow-clip-holdout", action="store_true", help="When only train sessions exist, hold out the last 20% of clips per class chronologically (strictly clip-grouped)")
    parser.add_argument("--final-eval", action="store_true", help="Evaluate frozen winner once on sealed eval sessions")
    args = parser.parse_args()

    set_seed(args.seed)
    device = torch.device("mps" if torch.backends.mps.is_available() else "cpu")

    if args.synthetic_smoke:
        mode = "SYNTHETIC_SMOKE_ONLY"
        xs, ys, splits, sessions, clips = generate_synthetic_windows(seed=args.seed)
    else:
        mode = "STAGED_REAL_LANDMARKS"
        xs, ys, splits, sessions, clips = load_jsonl_sessions(args.data_dir)

    train_mask = splits == "train"
    dev_mask = splits == "dev"
    eval_mask = splits == "eval"

    if train_mask.any() and not dev_mask.any() and args.allow_clip_holdout:
        mode = "STAGED_REAL_WITHIN_SESSION_CLIP_HOLDOUT"
        # Chronologically hold out the final 20% of distinct clipIDs per class (zero overlapping-window leakage!)
        new_train = np.zeros(len(xs), dtype=bool)
        new_dev = np.zeros(len(xs), dtype=bool)
        for cls_idx in range(len(CLASSES)):
            cls_indices = np.where(train_mask & (ys == cls_idx))[0]
            if len(cls_indices) == 0:
                continue
            seen_clips: List[str] = []
            seen_set = set()
            for idx in cls_indices:
                cid = str(clips[idx])
                if cid not in seen_set:
                    seen_set.add(cid)
                    seen_clips.append(cid)
            n_val = max(1, int(round(len(seen_clips) * 0.20)))
            val_clip_set = set(seen_clips[-n_val:])
            for idx in cls_indices:
                if str(clips[idx]) in val_clip_set:
                    new_dev[idx] = True
                else:
                    new_train[idx] = True
        train_mask = new_train
        dev_mask = new_dev

    if not train_mask.any() or not dev_mask.any():
        raise RuntimeError("Need both 'train' and 'dev' sessions (record a DEV session, or pass --allow-clip-holdout for within-session clip-grouped evaluation).")

    train_sessions = set(sessions[train_mask].tolist())
    dev_sessions = set(sessions[dev_mask].tolist())
    eval_sessions = set(sessions[eval_mask].tolist())
    if mode != "STAGED_REAL_WITHIN_SESSION_CLIP_HOLDOUT":
        if train_sessions & dev_sessions or train_sessions & eval_sessions or dev_sessions & eval_sessions:
            raise RuntimeError(
                f"Session leakage detected! train={sorted(train_sessions)} dev={sorted(dev_sessions)} eval={sorted(eval_sessions)}"
            )
    else:
        clip_overlap = set(clips[train_mask].tolist()) & set(clips[dev_mask].tolist())
        if clip_overlap:
            raise RuntimeError(f"Clip leakage detected: {sorted(clip_overlap)[:5]}")

    x_train_raw, y_train = xs[train_mask], ys[train_mask]
    x_dev_raw, y_dev = xs[dev_mask], ys[dev_mask]

    # Distance-invariant preprocessing + train-only standardization (zero leakage)
    x_train_proc = preprocess_windows(x_train_raw)
    x_dev_proc = preprocess_windows(x_dev_raw)
    mean = x_train_proc.mean(axis=(0, 1), keepdims=True)
    std = np.maximum(x_train_proc.std(axis=(0, 1), keepdims=True), 1e-3)
    x_train = ((x_train_proc - mean) / std).astype(np.float32)
    x_dev = ((x_dev_proc - mean) / std).astype(np.float32)

    print(
        f"==> Mode: {mode} | Device: {device} | Classes: {len(CLASSES)} | "
        f"Train: {len(x_train)}w ({len(train_sessions)} sess) | Dev: {len(x_dev)}w ({len(dev_sessions)} sess)"
    )

    # 1. Rule baseline on raw landmarks
    t0 = time.perf_counter()
    rule_preds = rule_baseline_predict(x_dev_raw)
    rule_ms = ((time.perf_counter() - t0) * 1000.0) / max(1, len(x_dev_raw))
    rule_metrics = compute_metrics(y_dev, rule_preds)
    rule_metrics["model"] = "RuleBaseline"
    rule_metrics["params"] = 0
    rule_metrics["train_seconds"] = 0.0
    rule_metrics["latency_ms_per_window"] = round(rule_ms, 4)

    results = [rule_metrics]
    trained_models: Dict[str, nn.Module] = {}
    best_name = "RuleBaseline"
    best_f1 = float(rule_metrics["macro_f1"])

    for name, ctor in [
        ("BiGRU", BiGRUClassifier),
        ("LSTM", LSTMClassifier),
        ("TCN", TCNClassifier),
    ]:
        set_seed(args.seed)
        metrics, model, _ = train_and_eval(name, ctor(), x_train_proc, y_train, x_dev, y_dev, mean, std, args.epochs, device)
        results.append(metrics)
        trained_models[name] = model
        if float(metrics["macro_f1"]) > best_f1:
            best_f1 = float(metrics["macro_f1"])
            best_name = name

    print("\n--- Dev Split Comparison ---")
    for r in results:
        print(
            f"  {r['model']:<13} macro-F1={r['macro_f1']:.4f}  acc={r['accuracy']:.4f}  "
            f"FA/idle-min={r['false_activations_per_idle_min_est']:<6}  "
            f"latency={r['latency_ms_per_window']:.4f}ms  params={r['params']}"
        )

    best_entry = next(r for r in results if r["model"] == best_name)
    print(f"\n--- Per-Class F1 ({best_name}) ---")
    for cls_name, f1_val in best_entry["per_class_f1"].items():
        print(f"  {cls_name:<20} F1={f1_val:.4f}")
    if best_entry.get("top_confusions"):
        print(f"\n--- Top Confusions ({best_name}) ---")
        for c in best_entry["top_confusions"]:
            print(f"  true={c['true']:<18} -> pred={c['pred']:<18} count={c['count']}")
    if best_entry.get("threshold_sweep"):
        print(f"\n--- Confidence Threshold Sweep ({best_name}) ---")
        for row in best_entry["threshold_sweep"]:
            print(f"  thr={row['threshold']:.2f}  macro-F1={row['macro_f1']:.4f}  acc={row['accuracy']:.4f}  FA/idle-min={row['fa_per_idle_min']}")

    out_dir = args.runs_dir / f"gesture_{mode.lower()}_{int(time.time())}"
    out_dir.mkdir(parents=True, exist_ok=True)

    # Export portable JSON weights for native Swift inference (BiGRU winner + TCN fallback)
    exported_models: Dict[str, str] = {}
    for export_name, arch_tag in [("BiGRU", "BiGRUClassifier_v1"), ("TCN", "TCNClassifier_v1")]:
        if export_name in trained_models:
            m_entry = next(r for r in results if r["model"] == export_name)
            sweep = m_entry.get("threshold_sweep", [])
            peak = max((row["macro_f1"] for row in sweep), default=0.0)
            rec_thr = max((row["threshold"] for row in sweep if row["macro_f1"] >= peak - 0.015), default=0.75)
            sha = export_model_json(
                arch_tag, trained_models[export_name], mean, std, rec_thr,
                out_dir / f"{export_name.lower()}_gesture_model.json"
            )
            exported_models[export_name] = sha

    # Optional sealed final evaluation
    final_eval_report = None
    if args.final_eval and eval_mask.any():
        x_eval_raw, y_eval = xs[eval_mask], ys[eval_mask]
        x_eval = ((preprocess_windows(x_eval_raw) - mean) / std).astype(np.float32)
        if best_name == "RuleBaseline":
            ev_preds = rule_baseline_predict(x_eval_raw)
        else:
            m = trained_models[best_name].eval()
            with torch.no_grad():
                ev_preds = m(torch.from_numpy(x_eval).to(device)).argmax(dim=1).cpu().numpy()
        final_eval_report = compute_metrics(y_eval, ev_preds)
        print(f"\n--- Sealed Eval ({best_name}, n={len(x_eval)}) ---")
        print(f"  macro-F1={final_eval_report['macro_f1']:.4f}  acc={final_eval_report['accuracy']:.4f}  FA/idle-min={final_eval_report['false_activations_per_idle_min_est']}")

    report = {
        "mode": mode,
        "seed": args.seed,
        "device": str(device),
        "epochs": args.epochs,
        "classes": CLASSES,
        "train_windows": int(len(x_train)),
        "dev_windows": int(len(x_dev)),
        "eval_windows": int(eval_mask.sum()),
        "train_sessions": sorted(train_sessions),
        "dev_sessions": sorted(dev_sessions),
        "eval_sessions": sorted(eval_sessions),
        "winner": best_name,
        "exported_models_sha256": exported_models,
        "results": results,
        "final_eval": final_eval_report,
    }
    (out_dir / "metrics.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
    for name, mdl in trained_models.items():
        torch.save(mdl.state_dict(), out_dir / f"{name.lower()}.pt")
    print(f"\n==> Winner: {best_name} (macro-F1={best_f1:.4f}) · saved to {out_dir}")


if __name__ == "__main__":
    main()
