"""Export the frame scorer (MobileCLIP2-S0 encoder + trained head) to Core ML.

Input  image      256x256 RGB (Vision resizes + centre-crops for us)
Output probs      [1, 6] softmax over CLASSES
       embedding  [1, 512] L2-normalised image embedding (used on device to
                  drop near-duplicate frames)

Usage:  python export_coreml.py --head runs/v1/head.npz \
            --out ../ios/Runner/HazardFrameScorer.mlpackage
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path

import coremltools as ct
import numpy as np
import open_clip
import torch
from timm.utils.model import reparameterize_model

from train import MODEL, PRETRAINED


class Scorer(torch.nn.Module):
    def __init__(self, visual: torch.nn.Module, W: np.ndarray, b: np.ndarray):
        super().__init__()
        self.visual = visual
        self.head = torch.nn.Linear(W.shape[1], W.shape[0])
        with torch.no_grad():
            self.head.weight.copy_(torch.from_numpy(W))
            self.head.bias.copy_(torch.from_numpy(b))

    def forward(self, image):
        f = self.visual(image)
        f = f / f.norm(dim=-1, keepdim=True)
        return torch.softmax(self.head(f), dim=-1), f


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--head", type=Path, required=True)
    ap.add_argument("--out", type=Path, required=True)
    a = ap.parse_args()

    h = np.load(a.head)
    classes = [str(c) for c in h["classes"]]
    model, _, _ = open_clip.create_model_and_transforms(MODEL, pretrained=PRETRAINED)
    visual = reparameterize_model(model.visual.eval())  # fuse MobileOne branches
    scorer = Scorer(visual, h["W"], h["b"]).eval()

    example = torch.rand(1, 3, 256, 256)
    with torch.no_grad():
        ref_probs, _ = scorer(example)
        # torch.jit is gone from recent PyTorch; coremltools takes torch.export.
        program = torch.export.export(scorer, (example,)).run_decompositions({})

    mlmodel = ct.convert(
        program,
        inputs=[ct.ImageType(name="image", shape=(1, 3, 256, 256), scale=1 / 255.0,
                             color_layout=ct.colorlayout.RGB)],
        outputs=[ct.TensorType(name="probs"), ct.TensorType(name="embedding")],
        convert_to="mlprogram",
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=ct.target.iOS16,
    )
    mlmodel.short_description = (
        "Scores a dashcam frame for road hazards: " + ", ".join(classes)
    )
    mlmodel.author = "RoadResolve team"
    mlmodel.license = "Model weights: MobileCLIP2 (Apple, see LICENSE); head trained on credited datasets"
    mlmodel.user_defined_metadata["classes"] = json.dumps(classes)
    if "threshold" in h:
        mlmodel.user_defined_metadata["hazard_threshold"] = f"{float(h['threshold']):.3f}"
    mlmodel.input_description["image"] = "Video frame, any size (resize + centre-crop to 256x256)"
    mlmodel.output_description["probs"] = "Probability per class, in metadata 'classes' order"
    mlmodel.output_description["embedding"] = "L2-normalised image embedding for de-duplication"
    a.out.parent.mkdir(parents=True, exist_ok=True)
    mlmodel.save(str(a.out))
    print("saved", a.out, "classes", classes)
    print("torch reference probs on random input:", ref_probs.numpy().round(3))


if __name__ == "__main__":
    main()
