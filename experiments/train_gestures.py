#!/usr/bin/env python3
"""
Task 05: Personal Gesture Model Training & Baseline Comparison (Christmas).

Compares four candidates under identical session-grouped splits and training budgets:
  1. Rule baseline (wrist-centered motion + pinch ratio + finger extension heuristic)
  2. BiGRU
  3. LSTM
  4. 1D Temporal Convolution (TCN)

Input:  Anonymized 30x69 trailing hand-landmark windows from studio/data/gestures/*.jsonl
        (or --synthetic-smoke for a seeded pipeline verification run; clearly labeled SYNTHETIC).
Output: Metrics report (macro-F1, confusion matrix, false activations per idle minute,
        inference latency ms/window) and checkpoints under local ignored studio/runs/.
"""

from __future__ import annotations

import argparse
import json
import math
import time
from pathlib import Path
from typing import Dict, List, Tuple

import numpy as np
import torch
import torch.nn as nn
from torch.utils.data import DataLoader, TensorDataset

CLASSES: List[str] = [
    "idle",
    "pinch_click",
    "two_finger_scroll",
    "desktop_left",
    "desktop_right",
    "mission_control",
    "open_palm_stop",
    "thumbs_up_confirm",
]
CLASS_TO_IDX: Dict[str, int] = {name: i for i, name in enumerate(CLASSES)}
WINDOW_LEN = 30
FEAT_DIM = 69


def set_seed(seed: int) -> None:
    np.random.seed(seed)
    torch.manual_seed(seed)


def load_jsonl_sessions(data_dir: Path) -> Tuple[np.ndarray, np.ndarray, np.ndarray, np.ndarray]:
    """Load real recorded sessions; reject invalid dimensions and preserve split tags."""
    xs, ys, splits, sessions = [], [], [], []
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
    if not xs:
        raise RuntimeError(f"No valid 30x69 gesture windows found in {data_dir}")
    return (
        np.stack(xs, axis=0),
        np.asarray(ys, dtype=np.int64),
        np.asarray(splits),
        np.asarray(sessions),
    )


def generate_synthetic_windows(seed: int = 42, per_class_train: int = 45, per_class_dev: int = 18):
    """Seeded procedural 30x69 windows for pipeline smoke testing ONLY (never live evidence)."""
    rng = np.random.default_rng(seed)
    xs, ys, splits, sessions = [], [], [], []

    def make_window(cls_name: str, session_bias: np.ndarray) -> np.ndarray:
        w = rng.normal(0.0, 0.08, size=(WINDOW_LEN, FEAT_DIM)).astype(np.float32)
        t = np.linspace(0.0, 1.0, WINDOW_LEN, dtype=np.float32)
        # Canonical feature indices: 63=vx, 64=vy, 65=palm_norm, 66=pinch_ratio, 67=mid_ratio, 68=angle
        w[:, 65] = 0.22 + rng.normal(0, 0.02, WINDOW_LEN)
        w[:, 66] = 0.72 + rng.normal(0, 0.06, WINDOW_LEN)
        w[:, 67] = 0.78 + rng.normal(0, 0.06, WINDOW_LEN)
        w[:, 68] = -1.55 + rng.normal(0, 0.12, WINDOW_LEN)

        if cls_name == "idle":
            # Typing/rest jitter with occasional mild wrist sway
            w[:, 63] = rng.normal(0.0, 0.12, WINDOW_LEN)
            w[:, 64] = rng.normal(0.0, 0.12, WINDOW_LEN)
        elif cls_name == "pinch_click":
            # Thumb-index ratio dips smoothly below 0.34 mid-window
            dip = np.exp(-((t - 0.55) / 0.18) ** 2)
            w[:, 66] = 0.68 - 0.44 * dip + rng.normal(0, 0.04, WINDOW_LEN)
            w[:, 24:26] += (-0.25 * dip)[:, None]
        elif cls_name == "two_finger_scroll":
            # Index + middle tips elevated, steady vertical velocity
            w[:, 25] -= 1.35
            w[:, 37] -= 1.35
            w[:, 49] += 0.35
            direction = rng.choice([-1.0, 1.0])
            w[:, 64] = direction * 0.45 + rng.normal(0, 0.08, WINDOW_LEN)
        elif cls_name == "desktop_left":
            w[:, 63] = 0.95 * np.sin(np.pi * t) + rng.normal(0, 0.10, WINDOW_LEN)
            w[:, 25] -= 1.2
            w[:, 37] -= 1.2
            w[:, 49] -= 1.1
        elif cls_name == "desktop_right":
            w[:, 63] = -0.95 * np.sin(np.pi * t) + rng.normal(0, 0.10, WINDOW_LEN)
            w[:, 25] -= 1.2
            w[:, 37] -= 1.2
            w[:, 49] -= 1.1
        elif cls_name == "mission_control":
            w[:, 64] = -0.95 * np.sin(np.pi * t) + rng.normal(0, 0.10, WINDOW_LEN)
            w[:, 25] -= 1.3
            w[:, 37] -= 1.3
            w[:, 49] -= 1.2
        elif cls_name == "open_palm_stop":
            # All fingertips wide & upright, steady zero velocity
            for tip_y_idx in (25, 37, 49, 61):
                w[:, tip_y_idx] -= 1.5
            w[:, 63] = rng.normal(0.0, 0.04, WINDOW_LEN)
            w[:, 64] = rng.normal(0.0, 0.04, WINDOW_LEN)
            w[:, 66] = 0.95 + rng.normal(0, 0.05, WINDOW_LEN)
        elif cls_name == "thumbs_up_confirm":
            # Thumb tip high, other fingers curled
            w[:, 13] -= 1.45
            for tip_y_idx in (25, 37, 49, 61):
                w[:, tip_y_idx] += 0.45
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
                for _ in range(n):
                    xs.append(make_window(cls_name, bias))
                    ys.append(CLASS_TO_IDX[cls_name])
                    splits.append(split_name)
                    sessions.append(sess)

    return (
        np.stack(xs, axis=0),
        np.asarray(ys, dtype=np.int64),
        np.asarray(splits),
        np.asarray(sessions),
    )


def rule_baseline_predict(x: np.ndarray) -> np.ndarray:
    """Simple hand-crafted rule baseline (displacement + pinch ratio + finger posture)."""
    preds = np.zeros(len(x), dtype=np.int64)
    for i, w in enumerate(x):
        min_pinch = float(w[:, 66].min())
        mean_vx = float(w[:, 63].mean())
        mean_vy = float(w[:, 64].mean())
        thumb_y = float(w[:, 13].mean())
        index_y = float(w[:, 25].mean())
        middle_y = float(w[:, 37].mean())
        ring_y = float(w[:, 49].mean())
        little_y = float(w[:, 61].mean())

        if min_pinch < 0.38:
            preds[i] = CLASS_TO_IDX["pinch_click"]
        elif thumb_y < -0.9 and index_y > 0.1 and middle_y > 0.1:
            preds[i] = CLASS_TO_IDX["thumbs_up_confirm"]
        elif index_y < -0.9 and middle_y < -0.9 and ring_y < -0.7 and little_y < -0.9 and abs(mean_vx) < 0.25 and abs(mean_vy) < 0.25:
            preds[i] = CLASS_TO_IDX["open_palm_stop"]
        elif mean_vx > 0.35:
            preds[i] = CLASS_TO_IDX["desktop_left"]
        elif mean_vx < -0.35:
            preds[i] = CLASS_TO_IDX["desktop_right"]
        elif mean_vy < -0.35 and ring_y < -0.6:
            preds[i] = CLASS_TO_IDX["mission_control"]
        elif index_y < -0.8 and middle_y < -0.8 and ring_y > 0.05 and abs(mean_vy) > 0.18:
            preds[i] = CLASS_TO_IDX["two_finger_scroll"]
        else:
            preds[i] = CLASS_TO_IDX["idle"]
    return preds


class BiGRUClassifier(nn.Module):
    def __init__(self, in_dim: int = FEAT_DIM, hidden: int = 48, num_classes: int = len(CLASSES)):
        super().__init__()
        self.gru = nn.GRU(in_dim, hidden, num_layers=1, batch_first=True, bidirectional=True)
        self.head = nn.Sequential(nn.Dropout(0.15), nn.Linear(hidden * 2, num_classes))

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        out, _ = self.gru(x)
        return self.head(out.mean(dim=1))


class LSTMClassifier(nn.Module):
    def __init__(self, in_dim: int = FEAT_DIM, hidden: int = 64, num_classes: int = len(CLASSES)):
        super().__init__()
        self.lstm = nn.LSTM(in_dim, hidden, num_layers=1, batch_first=True)
        self.head = nn.Sequential(nn.Dropout(0.15), nn.Linear(hidden, num_classes))

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        out, _ = self.lstm(x)
        return self.head(out.mean(dim=1))


class TCNClassifier(nn.Module):
    def __init__(self, in_dim: int = FEAT_DIM, channels: int = 64, num_classes: int = len(CLASSES)):
        super().__init__()
        self.net = nn.Sequential(
            nn.Conv1d(in_dim, channels, kernel_size=5, padding=2),
            nn.ReLU(),
            nn.Conv1d(channels, channels, kernel_size=5, padding=4, dilation=2),
            nn.ReLU(),
            nn.Dropout(0.15),
            nn.AdaptiveAvgPool1d(1),
        )
        self.head = nn.Linear(channels, num_classes)

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        h = self.net(x.transpose(1, 2)).squeeze(-1)
        return self.head(h)


def augment_batch(x: torch.Tensor) -> torch.Tensor:
    """Training-only augmentation: mild landmark noise + slight scale perturbation."""
    noise = torch.randn_like(x) * 0.025
    scale = 1.0 + (torch.rand(x.size(0), 1, 1, device=x.device) - 0.5) * 0.10
    return x * scale + noise


def compute_metrics(y_true: np.ndarray, y_pred: np.ndarray) -> Dict[str, object]:
    num_classes = len(CLASSES)
    cm = np.zeros((num_classes, num_classes), dtype=int)
    for t, p in zip(y_true, y_pred):
        cm[int(t), int(p)] += 1

    f1s = []
    for c in range(num_classes):
        tp = cm[c, c]
        fp = cm[:, c].sum() - tp
        fn = cm[c, :].sum() - tp
        denom = 2 * tp + fp + fn
        f1s.append(float(2 * tp / denom) if denom > 0 else 0.0)

    idle_mask = y_true == CLASS_TO_IDX["idle"]
    idle_count = int(idle_mask.sum())
    false_acts = int((y_pred[idle_mask] != CLASS_TO_IDX["idle"]).sum()) if idle_count > 0 else 0
    # At 4 windows/sec (0.25s stride), 240 windows ≈ 1 idle minute
    fa_per_idle_min = (false_acts / max(1, idle_count)) * 240.0

    return {
        "accuracy": float((y_true == y_pred).mean()),
        "macro_f1": float(np.mean(f1s)),
        "per_class_f1": {CLASSES[i]: round(f1s[i], 4) for i in range(num_classes)},
        "idle_windows": idle_count,
        "idle_false_activations": false_acts,
        "false_activations_per_idle_min_est": round(fa_per_idle_min, 2),
        "confusion_matrix": cm.tolist(),
    }


def train_and_eval(
    name: str,
    model: nn.Module,
    x_train: np.ndarray,
    y_train: np.ndarray,
    x_dev: np.ndarray,
    y_dev: np.ndarray,
    epochs: int,
    device: torch.device,
) -> Tuple[Dict[str, object], nn.Module]:
    model = model.to(device)
    ds = TensorDataset(torch.from_numpy(x_train), torch.from_numpy(y_train))
    loader = DataLoader(ds, batch_size=32, shuffle=True)
    opt = torch.optim.AdamW(model.parameters(), lr=2.5e-3, weight_decay=1e-2)
    loss_fn = nn.CrossEntropyLoss()

    t0 = time.perf_counter()
    model.train()
    for _ in range(epochs):
        for bx, by in loader:
            bx, by = augment_batch(bx.to(device)), by.to(device)
            opt.zero_grad()
            loss = loss_fn(model(bx), by)
            loss.backward()
            opt.step()
    train_sec = time.perf_counter() - t0

    model.eval()
    dev_tensor = torch.from_numpy(x_dev).to(device)
    with torch.no_grad():
        t_inf0 = time.perf_counter()
        logits = model(dev_tensor)
        if device.type == "mps":
            torch.mps.synchronize()
        inf_ms = ((time.perf_counter() - t_inf0) * 1000.0) / max(1, len(x_dev))
        preds = logits.argmax(dim=1).cpu().numpy()

    metrics = compute_metrics(y_dev, preds)
    metrics["model"] = name
    metrics["params"] = sum(p.numel() for p in model.parameters())
    metrics["train_seconds"] = round(train_sec, 3)
    metrics["latency_ms_per_window"] = round(inf_ms, 4)
    return metrics, model


def main() -> None:
    parser = argparse.ArgumentParser(description="Task 05 Gesture Model Trainer & Comparison")
    parser.add_argument("--data-dir", type=Path, default=Path("studio/data/gestures"))
    parser.add_argument("--runs-dir", type=Path, default=Path("studio/runs"))
    parser.add_argument("--epochs", type=int, default=20)
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument("--synthetic-smoke", action="store_true", help="Run seeded synthetic pipeline smoke test only")
    args = parser.parse_args()

    set_seed(args.seed)
    device = torch.device("mps" if torch.backends.mps.is_available() else "cpu")

    if args.synthetic_smoke:
        mode = "SYNTHETIC_SMOKE_ONLY"
        xs, ys, splits, sessions = generate_synthetic_windows(seed=args.seed)
    else:
        mode = "STAGED_REAL_LANDMARKS"
        xs, ys, splits, sessions = load_jsonl_sessions(args.data_dir)

    train_mask = splits == "train"
    dev_mask = splits == "dev"
    if not train_mask.any() or not dev_mask.any():
        raise RuntimeError("Dataset must contain both 'train' and 'dev' sessions with zero session overlap.")

    overlap = set(sessions[train_mask]).intersection(set(sessions[dev_mask]))
    if overlap:
        raise RuntimeError(f"Session leakage detected across train and dev splits: {sorted(overlap)}")

    x_train, y_train = xs[train_mask], ys[train_mask]
    x_dev, y_dev = xs[dev_mask], ys[dev_mask]

    print(f"==> Mode: {mode} | Device: {device} | Train windows: {len(x_train)} | Dev windows: {len(x_dev)}")

    # 1. Rule baseline
    t0 = time.perf_counter()
    rule_preds = rule_baseline_predict(x_dev)
    rule_ms = ((time.perf_counter() - t0) * 1000.0) / max(1, len(x_dev))
    rule_metrics = compute_metrics(y_dev, rule_preds)
    rule_metrics["model"] = "RuleBaseline"
    rule_metrics["params"] = 0
    rule_metrics["train_seconds"] = 0.0
    rule_metrics["latency_ms_per_window"] = round(rule_ms, 4)

    results = [rule_metrics]
    best_model = None
    best_name = "RuleBaseline"
    best_f1 = float(rule_metrics["macro_f1"])

    for name, ctor in [
        ("BiGRU", BiGRUClassifier),
        ("LSTM", LSTMClassifier),
        ("TCN", TCNClassifier),
    ]:
        set_seed(args.seed)
        metrics, trained = train_and_eval(name, ctor(), x_train, y_train, x_dev, y_dev, args.epochs, device)
        results.append(metrics)
        if float(metrics["macro_f1"]) > best_f1:
            best_f1 = float(metrics["macro_f1"])
            best_name = name
            best_model = trained

    for r in results:
        print(
            f"  {r['model']:<13} macro-F1={r['macro_f1']:.4f}  acc={r['accuracy']:.4f}  "
            f"FA/idle-min={r['false_activations_per_idle_min_est']:<5}  "
            f"latency={r['latency_ms_per_window']:.4f}ms  params={r['params']}"
        )

    out_dir = args.runs_dir / f"gesture_{mode.lower()}_{int(time.time())}"
    out_dir.mkdir(parents=True, exist_ok=True)
    report = {
        "mode": mode,
        "seed": args.seed,
        "device": str(device),
        "epochs": args.epochs,
        "train_windows": int(len(x_train)),
        "dev_windows": int(len(x_dev)),
        "train_sessions": sorted(set(sessions[train_mask].tolist())),
        "dev_sessions": sorted(set(sessions[dev_mask].tolist())),
        "winner": best_name,
        "results": results,
    }
    (out_dir / "metrics.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
    if best_model is not None:
        torch.save(best_model.state_dict(), out_dir / f"{best_name.lower()}.pt")
    print(f"==> Winner: {best_name} (macro-F1={best_f1:.4f}) · saved to {out_dir}")


if __name__ == "__main__":
    main()
