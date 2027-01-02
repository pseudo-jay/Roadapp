"""Train the road-hazard frame scorer.

Model = MobileCLIP2-S0 image encoder (frozen, Apple, built for iPhone) + one
linear layer. The linear layer is a blend of
  * a logistic-regression probe trained on our images, and
  * MobileCLIP's zero-shot text classifier ("a photo of a fallen tree lying
    across a road", ...), which helps classes with few training images.
Both are linear in the image embedding, so the blend is still one layer:
    logits = W_probe·x + b_probe + alpha · scale · T·x
alpha is picked on the validation split.

Outputs (in --out): head.npz (W, b, classes), metrics.json, confusion.txt.

Usage:  python train.py --data DATA --out runs/v1
"""

from __future__ import annotations

import argparse
import csv
import json
from pathlib import Path

import numpy as np
import open_clip
import torch
from PIL import Image, ImageOps
from sklearn.linear_model import LogisticRegression
from sklearn.metrics import classification_report, confusion_matrix, roc_auc_score
from sklearn.model_selection import train_test_split

from fetch_data import CLASSES

MODEL, PRETRAINED = "MobileCLIP2-S0", "dfndr2b"

PROMPTS = {
    "clear_road": [
        "a dashcam photo of a clear empty road",
        "a photo of a normal road with traffic",
        "a photo of a dry road surface",
        "a dashcam view of a highway on a sunny day",
    ],
    "snow_ice": [
        "a photo of a snow covered road",
        "a dashcam photo of an icy road in winter",
        "a photo of slush and snow on the road surface",
        "a road covered in ice",
    ],
    "animal": [
        "a photo of a dead deer on the road",
        "a photo of roadkill on the side of the road",
        "a dead animal lying on the pavement",
        "a deer standing in the road",
    ],
    "fallen_tree": [
        "a photo of a fallen tree lying across a road",
        "a tree blocking the road after a storm",
        "a large branch fallen on the road",
        "a log lying in the road",
    ],
    "pothole": [
        "a photo of a pothole in the road",
        "a damaged road with broken asphalt",
        "a road with large cracks and holes",
    ],
    "debris": [
        "a photo of debris in the road",
        "a box lying in the middle of the road",
        "a lost object on the road",
        "a tire lying on the highway",
    ],
}


def load_model():
    model, _, preprocess = open_clip.create_model_and_transforms(MODEL, pretrained=PRETRAINED)
    model.eval()
    tok = open_clip.get_tokenizer(MODEL)
    return model, preprocess, tok


@torch.no_grad()
def text_classifier(model, tok) -> np.ndarray:
    rows = []
    for c in CLASSES:
        t = model.encode_text(tok(PROMPTS[c]))
        t = t / t.norm(dim=-1, keepdim=True)
        m = t.mean(0)
        rows.append((m / m.norm()).numpy())
    return np.stack(rows)  # [C, D]


@torch.no_grad()
def embed(model, preprocess, paths: list[Path], flip=False, bs=32) -> np.ndarray:
    out = []
    for i in range(0, len(paths), bs):
        ims = []
        for p in paths[i : i + bs]:
            im = Image.open(p).convert("RGB")
            if flip:
                im = ImageOps.mirror(im)
            ims.append(preprocess(im))
        f = model.encode_image(torch.stack(ims))
        out.append((f / f.norm(dim=-1, keepdim=True)).numpy())
        if (i // bs) % 10 == 0:
            print(f"  embedded {i + len(ims)}/{len(paths)}", flush=True)
    return np.concatenate(out)


def softmax(z):
    z = z - z.max(1, keepdims=True)
    e = np.exp(z)
    return e / e.sum(1, keepdims=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--data", type=Path, required=True)
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--max-false-alarm", type=float, default=0.10,
                    help="share of clear-road frames allowed over the hazard threshold")
    a = ap.parse_args()
    a.out.mkdir(parents=True, exist_ok=True)

    rows = list(csv.DictReader((a.data / "manifest.csv").open()))
    rows = [r for r in rows if (a.data / r["file"]).exists()]
    paths = [a.data / r["file"] for r in rows]
    y = np.array([CLASSES.index(r["class"]) for r in rows])
    sources = [r["source"] for r in rows]
    print("images per class:", {c: int((y == i).sum()) for i, c in enumerate(CLASSES)})

    model, preprocess, tok = load_model()
    # Per-image cache so adding data only embeds the new images.
    cache = a.out / "embeddings.npz"
    known: dict[str, tuple[np.ndarray, np.ndarray]] = {}
    if cache.exists():
        c = np.load(cache)
        known = {str(k): (v, vf) for k, v, vf in zip(c["files"], c["x"], c["xf"])}
    todo = [p for p, r in zip(paths, rows) if r["file"] not in known]
    if todo:
        print(f"embedding {len(todo)} new images")
        new, newf = embed(model, preprocess, todo), embed(model, preprocess, todo, flip=True)
        for p, v, vf in zip(todo, new, newf):
            known[str(p.relative_to(a.data))] = (v, vf)
        np.savez(cache, files=np.array(list(known)), x=np.stack([v for v, _ in known.values()]),
                 xf=np.stack([vf for _, vf in known.values()]))
    x = np.stack([known[r["file"]][0] for r in rows])
    xf = np.stack([known[r["file"]][1] for r in rows])

    # Drop near-identical images (same photo scraped into two datasets, or a
    # resized copy) so a copy can't sit in both train and validation.
    sim = x.astype(np.float32) @ x.astype(np.float32).T
    np.fill_diagonal(sim, 0)
    dup = np.zeros(len(y), bool)
    for i in range(len(y)):
        if not dup[i]:
            dup[np.where(sim[i, i + 1:] > 0.97)[0] + i + 1] = True
    del sim
    print(f"near-duplicates dropped: {int(dup.sum())}")
    keep = np.where(~dup)[0]
    x, xf, y = x[keep], xf[keep], y[keep]
    sources = [sources[i] for i in keep]

    idx = np.arange(len(y))
    tr, va = train_test_split(idx, test_size=0.2, stratify=y, random_state=7)

    # Probe: train on originals + mirrored copies.
    xtr = np.concatenate([x[tr], xf[tr]])
    ytr = np.concatenate([y[tr], y[tr]])
    probe = LogisticRegression(C=2.0, max_iter=3000, class_weight="balanced")
    probe.fit(xtr, ytr)

    T = text_classifier(model, tok)
    scale = float(model.logit_scale.exp())
    zs_val = x[va] @ T.T * scale
    print("zero-shot val accuracy:", float((zs_val.argmax(1) == y[va]).mean()))

    def blended(xs, alpha):
        return xs @ probe.coef_.T + probe.intercept_ + alpha * (xs @ T.T * scale)

    # Pick alpha by macro recall on validation (every class counts equally).
    best = None
    for alpha in [0, 0.05, 0.1, 0.2, 0.3, 0.5, 0.75, 1.0]:
        pred = blended(x[va], alpha).argmax(1)
        rec = np.mean([(pred[y[va] == i] == i).mean() for i in range(len(CLASSES)) if (y[va] == i).any()])
        print(f"alpha={alpha:<5} macro recall={rec:.3f} acc={(pred == y[va]).mean():.3f}")
        if best is None or rec > best[1]:
            best = (alpha, rec)
    alpha = best[0]

    W = probe.coef_ + alpha * scale * T  # [C, D]
    b = probe.intercept_
    logits = x[va] @ W.T + b
    pred = logits.argmax(1)
    p = softmax(logits)
    hazard = 1 - p[:, CLASSES.index("clear_road")]
    is_hazard = (y[va] != CLASSES.index("clear_road")).astype(int)

    # Threshold for "this frame shows a hazard": keep clear-road false alarms
    # at or under --max-false-alarm on validation.
    clear_scores = np.sort(hazard[is_hazard == 0])
    q = int(np.ceil((1 - a.max_false_alarm) * len(clear_scores))) - 1
    threshold = float(clear_scores[q]) if len(clear_scores) else 0.5
    np.savez(a.out / "val_scores.npz", hazard=hazard, is_hazard=is_hazard, pred=pred, y=y[va])
    threshold = max(threshold, 0.5)

    labels = list(range(len(CLASSES)))
    report = classification_report(y[va], pred, labels=labels, target_names=CLASSES, output_dict=True, zero_division=0)
    cm = confusion_matrix(y[va], pred, labels=labels)
    metrics = {
        "model": f"{MODEL} ({PRETRAINED}) + linear head",
        "alpha": alpha,
        "train_images": int(len(tr)),
        "val_images": int(len(va)),
        "val_accuracy": float((pred == y[va]).mean()),
        "hazard_vs_clear_auc": float(roc_auc_score(is_hazard, hazard)),
        "hazard_recall_at_0.5": float((hazard[is_hazard == 1] >= 0.5).mean()),
        "clear_false_alarm_at_0.5": float((hazard[is_hazard == 0] >= 0.5).mean()),
        "hazard_threshold": threshold,
        "hazard_recall_at_threshold": float((hazard[is_hazard == 1] >= threshold).mean()),
        "clear_false_alarm_at_threshold": float((hazard[is_hazard == 0] >= threshold).mean()),
        "per_class": {c: {k: round(report[c][k], 3) for k in ("precision", "recall", "f1-score", "support")} for c in CLASSES},
        "images_per_source": {s: sources.count(s) for s in sorted(set(sources))},
        "near_duplicates_dropped": int(dup.sum()),
        "val_accuracy_per_source": {
            s: round(float((pred[m] == y[va][m]).mean()), 3)
            for s in sorted(set(sources))
            if (m := np.array([sources[i] == s for i in va])).sum() >= 10
        },
    }
    (a.out / "metrics.json").write_text(json.dumps(metrics, indent=2))
    with (a.out / "confusion.txt").open("w") as f:
        f.write("rows = true class, columns = predicted\n")
        f.write(" " * 12 + " ".join(f"{c[:8]:>8}" for c in CLASSES) + "\n")
        for i, c in enumerate(CLASSES):
            f.write(f"{c:>12}" + " ".join(f"{v:>8}" for v in cm[i]) + "\n")
    np.savez(a.out / "head.npz", W=W.astype(np.float32), b=b.astype(np.float32), classes=np.array(CLASSES),
             threshold=np.float32(threshold))
    print(json.dumps(metrics, indent=2))
    print((a.out / "confusion.txt").read_text())


if __name__ == "__main__":
    main()
