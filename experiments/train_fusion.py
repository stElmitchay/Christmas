"""Offline synthetic privacy recommendation experiment. No connection to live policy."""
import json
from pathlib import Path
from time import time_ns

import numpy as np

from train_approach import HZ, intersection, simulate

SOURCES = ("approach", "screen", "gaze", "voice", "gesture")
TRAIN_SESSIONS = 20
SEED = 4040


def session(index):
    rng = np.random.default_rng(SEED + index)
    noise = rng.uniform(0.06, 0.22)
    rows = []
    # One decision per walk, before the earliest possible crossing in simulate().
    k = 2 * HZ
    for _, entry, points, visible in simulate(SEED + 1000 + index, 100):
        history = points[k-HZ:k+1]
        eta = intersection(history)
        motion = [float(eta is not None), eta if eta is not None else 4.,
                  *history[-1], *(history[-1] - history[0])]
        approaching = entry is not None and k < entry <= k + 2 * HZ
        private = rng.random() < 0.5
        # Scripted cues only. A gaze cue models a glance toward the desk along
        # an intersecting path. Voice and gesture indicate a privacy preference.
        aimed = eta is not None and 0 < eta <= 2
        cues = [private, aimed, private, private]
        observed = np.logical_xor(cues, rng.random(4) < [0.04, noise, noise, noise])
        missing = rng.random(5) < [0.05, 0.12, 0.25, 0.55, 0.45]
        missing[0] |= not visible[k]
        rows.append([index, *motion, *observed, *missing, approaching, private and approaching])
    return np.array(rows, dtype=float)


def fit(x, y):
    # Regularized logistic regression with unpenalized intercept.
    design = np.column_stack((np.ones(len(x)), x))
    weights = np.zeros(design.shape[1])
    for _ in range(300):
        residual = predict(x, weights) - y
        gradient = design.T @ residual / len(x)
        gradient[1:] += 0.002 * weights[1:]
        weights -= 0.2 * gradient
    return weights


def predict(x, weights):
    return 1 / (1 + np.exp(-(x @ weights[1:] + weights[0])))


def metrics(alert, target):
    return dict(false_alerts=int((alert & ~target).sum()), misses=int((~alert & target).sum()))


def main():
    rows = np.vstack([session(i) for i in range(TRAIN_SESSIONS + 8)])
    groups = rows[:, 0].astype(int)
    train = groups < TRAIN_SESSIONS
    dev = ~train
    motion, cues = rows[:, 1:7], rows[:, 7:11]
    missing = rows[:, 11:16].astype(bool)
    entry, target = rows[:, -2:].astype(bool).T
    risk = np.zeros(len(rows))
    for fold in range(5):
        held = train & (groups % 5 == fold)
        source = train & ~held & ~missing[:, 0]
        risk[held] = predict(motion[held], fit(motion[source], entry[source]))
    source = train & ~missing[:, 0]
    base = fit(motion[source], entry[source])
    risk[dev] = predict(motion[dev], base)
    values = np.column_stack((risk, cues))
    values[missing] = 0
    truth = target[dev]
    thresholds = (0.2, 0.3, 0.4, 0.5)
    results = {"rules": {t: metrics((values[dev, 0] >= t) & (values[dev, 1] == 1), truth)
                         for t in thresholds}}
    weights = {}
    for omitted in (None, *SOURCES):
        keep = [i for i, name in enumerate(SOURCES) if name != omitted]
        x = np.column_stack((values[:, keep], missing[:, keep]))
        key = "fusion" if omitted is None else "without_" + omitted
        model = fit(x[train], target[train])
        weights[key] = model.tolist()
        scores = predict(x[dev], model)
        results[key] = {t: metrics(scores >= t, truth) for t in thresholds}
    report = dict(mode="synthetic only", seed=SEED, train_sessions=TRAIN_SESSIONS,
                  dev_sessions=8, positives=int(truth.sum()), negatives=int((~truth).sum()),
                  thresholds=thresholds, results=results)
    run = Path(__file__).resolve().parents[1] / "runs" / f"fusion_synthetic_{time_ns()}"
    run.mkdir()
    (run / "metrics.json").write_text(json.dumps(report, indent=2))
    (run / "weights.json").write_text(json.dumps(dict(approach=base.tolist(), **weights)))
    print(run, json.dumps(report))


if __name__ == "__main__":
    main()
