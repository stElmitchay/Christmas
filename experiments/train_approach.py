"""Offline Ghost Shield benchmark. All coordinates and walks are synthetic."""
import json
from pathlib import Path
from time import time_ns

import numpy as np
import torch
from torch import nn

HZ = 10
HORIZON = 3
KINDS = ("approach", "pass", "turn", "stop", "diagonal")
METHODS = ("zone", "velocity", "gru")


def simulate(seed, count):
    rng = np.random.default_rng(seed)
    walks = []
    for i in range(count):
        kind = KINDS[i % len(KINDS)]
        t = np.arange(101) / HZ
        speed = rng.uniform(.75, 1.65)
        start = rng.uniform(4.6, 6.8)
        distance = speed * t
        x = start - distance
        y = np.full_like(x, rng.uniform(.15, .85))
        side = rng.choice([-1, 1])
        if kind == "pass":
            y += side * rng.uniform(1, 1.7)
        elif kind in ("turn", "stop"):
            remaining = rng.uniform(.35, 2.6)
            after = np.maximum(0, distance - (start - 1 - remaining))
            x += after
            if kind == "turn":
                y += side * after
        elif kind == "diagonal":
            y += side * (x - 1) * rng.uniform(.12, .5)
        truth = np.column_stack((x, y))
        inside = np.flatnonzero(((truth >= 0) & (truth <= 1)).all(axis=1))
        entry = int(inside[0]) if inside.size else None
        # No post-crossing samples, no interpolation using future observations.
        observed = truth[:entry] + rng.normal(0, .026, truth[:entry].shape)
        visible = rng.random(len(observed)) > .05
        visible[0] = True
        observed = observed[np.maximum.accumulate(np.where(visible, np.arange(len(visible)), 0))]
        walks.append((kind, entry, observed, visible))
    return walks


def windows(walks):
    batches, labels, records = [], [], []
    for walk, (_, entry, points, visible) in enumerate(walks):
        velocity = np.diff(points, axis=0, prepend=points[:1]) * HZ
        heading = velocity / np.maximum(np.linalg.norm(velocity, axis=1, keepdims=True), 1e-6)
        distance = np.linalg.norm(points - points.clip(0, 1), axis=1)
        features = np.column_stack((points, velocity, heading, distance, visible))
        for k in range(HZ, len(points)):
            if not visible[k]:
                continue
            eta = (entry - k) / HZ if entry is not None else np.inf
            positive = eta <= HORIZON
            labels.append([float(positive), eta if positive else 0])
            history = features[k-HZ:k+1].copy()
            history[0, 2:6] = 0
            batches.append(history)
            records.append((walk, k))
    return torch.tensor(np.stack(batches), dtype=torch.float32), torch.tensor(labels), records


class ApproachGRU(nn.Module):
    def __init__(self):
        super().__init__()
        self.gru = nn.GRU(8, 24, batch_first=True)
        self.head = nn.Linear(24, 2)

    def forward(self, x):
        _, h = self.gru(x)
        out = self.head(h[0])
        return out[:, 0], HORIZON * out[:, 1].sigmoid()


def train(walks):
    x, y, _ = windows(walks)
    model = ApproachGRU()
    opt = torch.optim.Adam(model.parameters(), lr=.004)
    for _ in range(12):
        for idx in torch.randperm(len(x)).split(256):
            logits, eta = model(x[idx])
            positive, target = y[idx].unbind(1)
            loss = nn.functional.binary_cross_entropy_with_logits(logits, positive)
            loss += ((eta - target).abs() * positive).sum() / positive.sum().clamp_min(1)
            opt.zero_grad()
            loss.backward()
            opt.step()
    return model.eval()


def intersection(points):
    # Intersect the next three seconds of a ray with both desk-axis intervals.
    start, end = 0., float(HORIZON)
    for pos, speed in zip(points[-1], points[-1] - points[0]):
        if abs(speed) < 1e-6:
            if not 0 <= pos <= 1:
                return None
            continue
        a, b = sorted((-pos / speed, (1 - pos) / speed))
        start, end = max(start, a), min(end, b)
    return start if start <= end else None


@torch.inference_mode()
def evaluate(model, walks):
    x, _, records = windows(walks)
    logits, eta = model(x)
    rows = [dict(kind=kind, entry=None if entry is None else entry / HZ,
                 alerts={}, path=points.round(3).tolist()) for kind, entry, points, _ in walks]
    for i, (walk, k) in enumerate(records):
        alerts = rows[walk]["alerts"]
        window = x[i].numpy()
        hit = intersection(window[:, :2])
        if window[-1, 6] <= 2.5:
            alerts.setdefault("zone", [k / HZ, None])
        if hit is not None:
            alerts.setdefault("velocity", [k / HZ, float(hit)])
        if logits[i] >= 0:
            alerts.setdefault("gru", [k / HZ, float(eta[i])])
    return rows


def summarize(rows, method):
    positives = [r for r in rows if r["entry"] is not None]
    negatives = len(rows) - len(positives)
    leads, errors = [], []
    for row in positives:
        if method in row["alerts"]:
            at, eta = row["alerts"][method]
            lead = row["entry"] - at
            leads.append(lead)
            if eta is not None:
                errors.append(abs(eta - lead))
    false = sum(r["entry"] is None and method in r["alerts"] for r in rows)
    return dict(approaches=len(positives), at_least_2s=sum(t >= 2 - 1e-6 for t in leads),
                misses=len(positives)-len(leads), median_alert_lead_s=round(float(np.median(leads)), 3) if leads else None,
                eta_mae_s=round(float(np.mean(errors)), 3) if errors else None,
                negative_walks=negatives, false_alerts=false, false_per_100=round(false*100/negatives, 2))


def main():
    torch.set_num_threads(2)
    torch.manual_seed(42)
    model = train(simulate(42, 400))
    rows = evaluate(model, simulate(43, 150))
    metrics = {m: summarize(rows, m) for m in METHODS}
    run = Path(__file__).resolve().parents[1] / "runs" / f"approach_{time_ns()}"
    run.mkdir(parents=True)
    torch.save(model.state_dict(), run / "gru.pt")
    (run / "metrics.json").write_text(json.dumps(metrics, indent=2))
    (run / "walks.json").write_text(json.dumps(rows))
    template = Path(__file__).with_name("approach_report.html").read_text()
    data = json.dumps(dict(rows=rows, metrics=metrics), allow_nan=False)
    (run / "report.html").write_text(template.replace("DATA_HERE", data))
    print(run, json.dumps(metrics, indent=2))


if __name__ == "__main__":
    main()
