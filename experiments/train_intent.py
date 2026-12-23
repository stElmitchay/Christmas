"""Offline synthetic command benchmark. Run from studio with python3 experiments/train_intent.py."""
import json
import random
import re
import time
from collections import Counter
from pathlib import Path

import torch
from transformers import BertForSequenceClassification, BertTokenizer

REVISION = "30b0a37ccaaa32f332884b96992754e246e48c5f"
# Each row holds separate training and development phrase families.
PHRASES = {
    "shield": ("hide my screen|cover the display|enable privacy|shield my desk|hide my windows|activate privacy mode",
               "conceal my display|turn the shield on|protect my screen|cover up my windows"),
    "brief": ("give me a briefing|report office activity|how many people are here|summarize arrivals|count the visitors|read the office report",
              "who came in today|give an office update|what is the visitor count|brief me on arrivals"),
    "inspect": ("explain this selection|inspect this area|read the selected text|describe this region|what is highlighted|look at this section",
                "what does this say|explain the highlighted part|describe my selection|read this area"),
    "lights": ("switch on the lamp|turn the lights on|light up the room|enable the desk light|turn on the bulb|switch the lights on",
               "illuminate the room|activate the lamp|turn my light on|switch on the ceiling lights"),
    "stop": ("stop now|cancel the action|abort this|stop everything|halt the assistant|cancel all commands",
             "stop what you are doing|abort the operation|cancel that|halt immediately"),
    "unknown": ("how is the weather|what time is it|do not stop|leave the lamp off|do not hide my screen|skip the briefing|ignore this area|the office is quiet|open my mail|play music",
                "don't turn on the lights|do not cover the display|no briefing today|never inspect this|keep going|the bus stop is nearby|where are my keys|turn the lamp off"),
}


def examples(split):
    prefixes = ("", "please ", "can you ", "christmas ", "could you ") if not split else ("",)
    return [(prefix + phrase, label) for label, pair in PHRASES.items()
            for phrase in pair[split].split("|") for prefix in prefixes]


def features(text):
    words = text.split()
    return set(words + list(zip(words, words[1:])) + [text[i:i+3] for i in range(len(text)-2)])


def benchmark():
    torch.manual_seed(42)
    torch.set_num_threads(2)
    train, dev = examples(0), examples(1)
    for label, (phrases, _) in PHRASES.items():
        if label != "unknown":
            train.extend((prefix + phrase, "unknown") for phrase in phrases.split("|")
                         for prefix in ("do not ", "don't ", "never ", "we talked about how to "))
    random.Random(42).shuffle(train)
    labels = list(PHRASES)
    output = Path("runs") / f"intent_synthetic_{time.time_ns()}"
    output.mkdir()
    report = {"revision": REVISION, "seed": 42, "train": len(train), "dev": len(dev)}

    def score(name, predictions):
        counts = Counter((label, pred) for (_, label), pred in zip(dev, predictions, strict=True))
        f1 = [2 * counts[key, key] / (sum(y == key for _, y in dev) + predictions.count(key))
              for key in labels]
        report[name] = {"macro_f1": sum(f1) / len(f1),
                        "false_accepts_of_8": 8 - counts["unknown", "unknown"],
                        "errors": [(x, y, p) for (x, y), p in zip(dev, predictions) if y != p]}
        print(name, round(report[name]["macro_f1"], 3), report[name]["false_accepts_of_8"])

    patterns = ("hide|privacy|shield|cover", "briefing|office|visitors|arrivals",
                "explain|inspect|read|describe", "lamp|lights|bulb|light", "stop|cancel|abort|halt")
    score("rules", [next((label for label, regex in zip(labels, patterns)
                          if re.search(rf"\b({regex})\b", x)), "unknown") for x, _ in dev])
    vectors = [(features(x), y) for x, y in train]
    def nearest(query):
        return max(vectors, key=lambda pair: len(pair[0] & query) / len(pair[0] | query))[1]

    score("ngram", [nearest(features(x)) for x, _ in dev])
    tokenizer = BertTokenizer(vocab="runs/bert/vocab.txt")
    model = BertForSequenceClassification.from_pretrained(
        "runs/bert", local_files_only=True, use_safetensors=True, id2label=dict(enumerate(labels)),
        label2id={key: i for i, key in enumerate(labels)})
    optimizer = torch.optim.AdamW(model.parameters(), lr=0.0003)

    def encode(rows):
        return tokenizer([x for x, _ in rows], padding=True, return_tensors="pt")

    inputs = encode(train)
    targets = torch.tensor([labels.index(y) for _, y in train])
    for epoch in range(20):
        model.train()
        for idx in torch.randperm(len(train)).split(16):
            optimizer.zero_grad()
            loss = model(**{k: v[idx] for k, v in inputs.items()}, labels=targets[idx]).loss
            loss.backward()
            optimizer.step()
    model.eval()
    with torch.no_grad():
        probs = model(**encode(dev)).logits.softmax(-1)
        for threshold in (0, 0.8):
            score(f"bert_{threshold}", [labels[int(p.argmax())] if p.max() >= threshold else "unknown"
                                        for p in probs])
    model.save_pretrained(output)
    tokenizer.save_pretrained(output)
    (output / "metrics.json").write_text(json.dumps(report, indent=2))
    print(output)


if __name__ == "__main__":
    benchmark()
