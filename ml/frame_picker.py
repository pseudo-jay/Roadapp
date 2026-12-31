"""Pick the best hazard frames from a dashcam video.

This is the reference version of the algorithm the iPhone app runs
(lib/models/video_frames.dart + ios/Runner/RoadVideoAnalyzer.swift); keep the two in step.

1. Sample the video at 2 frames per second.
2. Score each frame with the model: hazard = 1 - P(clear_road), plus the
   most likely hazard class.
3. Score sharpness (variance of the Laplacian on a 256 px grayscale copy),
   ranked within the video so it works in any light.
4. quality = hazard * (0.6 + 0.4 * sharpness_rank)
5. Greedy pick, best first: skip a frame within 2 s of one already picked, or
   whose embedding is nearly the same (cosine > 0.92). Keep up to 8 frames
   with hazard >= the threshold calibrated in train.py (clear-road false
   alarms <= 10% on validation). If none pass, return the 3 best marked low-confidence,
   so the driver can still choose.

Usage:  python frame_picker.py video.mp4 --head runs/v1/head.npz --out picks/
"""

from __future__ import annotations

import argparse
import json
from dataclasses import asdict, dataclass
from pathlib import Path

import cv2
import numpy as np
import open_clip
import torch
from PIL import Image

from train import MODEL, PRETRAINED

SAMPLE_FPS = 2.0
MIN_GAP_S = 2.0
MAX_SIMILARITY = 0.92
MAX_PICKS = 8
HAZARD_THRESHOLD = 0.5  # overridden by the calibrated value in head.npz
FALLBACK_PICKS = 3


@dataclass
class Frame:
    t: float
    hazard: float
    label: str
    confidence: float
    sharpness: float
    quality: float = 0.0
    low_confidence: bool = False


def sharpness(bgr: np.ndarray) -> float:
    g = cv2.cvtColor(bgr, cv2.COLOR_BGR2GRAY)
    h, w = g.shape
    s = 256 / max(h, w)
    g = cv2.resize(g, (int(w * s), int(h * s)))
    return float(cv2.Laplacian(g, cv2.CV_64F).var())


def pick(frames: list[Frame], emb: np.ndarray, threshold: float = HAZARD_THRESHOLD) -> list[int]:
    """Indices of the chosen frames, best first. Pure, for tests."""
    if not frames:
        return []
    sharp = np.array([f.sharpness for f in frames])
    # Rank in 0..1 within this video; equal values share a rank.
    less = (sharp[None, :] < sharp[:, None]).sum(1)
    equal = (sharp[None, :] == sharp[:, None]).sum(1)
    rank = (less + (equal - 1) / 2) / max(len(frames) - 1, 1) if len(frames) > 1 else np.ones(1)
    for f, r in zip(frames, rank):
        f.quality = f.hazard * (0.6 + 0.4 * float(r))
    order = sorted(range(len(frames)), key=lambda i: -frames[i].quality)

    def greedy(candidates, limit):
        chosen: list[int] = []
        for i in candidates:
            if any(abs(frames[i].t - frames[j].t) < MIN_GAP_S for j in chosen):
                continue
            if any(float(emb[i] @ emb[j]) > MAX_SIMILARITY for j in chosen):
                continue
            chosen.append(i)
            if len(chosen) == limit:
                break
        return chosen

    chosen = greedy([i for i in order if frames[i].hazard >= threshold], MAX_PICKS)
    if not chosen:
        chosen = greedy(order, FALLBACK_PICKS)
        for i in chosen:
            frames[i].low_confidence = True
    return chosen


class Scorer:
    def __init__(self, head: Path):
        h = np.load(head)
        self.W, self.b = h["W"], h["b"]
        self.classes = [str(c) for c in h["classes"]]
        self.threshold = float(h["threshold"]) if "threshold" in h else HAZARD_THRESHOLD
        self.model, _, self.pre = open_clip.create_model_and_transforms(MODEL, pretrained=PRETRAINED)
        self.model.eval()

    @torch.no_grad()
    def __call__(self, rgb_images: list[Image.Image]):
        f = self.model.encode_image(torch.stack([self.pre(im) for im in rgb_images]))
        f = (f / f.norm(dim=-1, keepdim=True)).numpy()
        z = f @ self.W.T + self.b
        z = np.exp(z - z.max(1, keepdims=True))
        return z / z.sum(1, keepdims=True), f


def analyze(video: Path, scorer: Scorer):
    cap = cv2.VideoCapture(str(video))
    fps = cap.get(cv2.CAP_PROP_FPS) or 30
    step = max(int(round(fps / SAMPLE_FPS)), 1)
    raw, times, sharps, i = [], [], [], 0
    while True:
        ok, bgr = cap.read()
        if not ok:
            break
        if i % step == 0:
            raw.append(bgr)
            times.append(i / fps)
            sharps.append(sharpness(bgr))
        i += 1
    cap.release()
    probs, emb = [], []
    for k in range(0, len(raw), 16):
        ims = [Image.fromarray(cv2.cvtColor(b, cv2.COLOR_BGR2RGB)) for b in raw[k : k + 16]]
        p, e = scorer(ims)
        probs.append(p)
        emb.append(e)
    probs, emb = np.concatenate(probs), np.concatenate(emb)
    clear = scorer.classes.index("clear_road")
    frames = []
    for t, p, s in zip(times, probs, sharps):
        hz = p.copy()
        hz[clear] = 0
        k = int(hz.argmax())
        frames.append(Frame(t=t, hazard=float(1 - p[clear]), label=scorer.classes[k],
                            confidence=float(p[k]), sharpness=s))
    return frames, emb, raw


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("video", type=Path)
    ap.add_argument("--head", type=Path, required=True)
    ap.add_argument("--out", type=Path, required=True)
    a = ap.parse_args()
    a.out.mkdir(parents=True, exist_ok=True)
    scorer = Scorer(a.head)
    frames, emb, raw = analyze(a.video, scorer)
    chosen = pick(frames, emb, scorer.threshold)
    for rank, i in enumerate(chosen):
        cv2.imwrite(str(a.out / f"pick{rank + 1}_{frames[i].t:05.1f}s_{frames[i].label}.jpg"), raw[i])
    result = {"sampled": len(frames), "picks": [asdict(frames[i]) for i in chosen],
              "timeline": [round(f.hazard, 3) for f in frames]}
    (a.out / "picks.json").write_text(json.dumps(result, indent=2))
    print(json.dumps(result["picks"], indent=2))


if __name__ == "__main__":
    main()
