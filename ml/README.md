# Road-hazard frame scorer

The model behind **Record Road Video**. You say "Hey Siri, record the road with
Clear Roads", the phone records one minute through the windshield, and this
model scans the clip on the phone. It offers you the frames that best show a
hazard, and once you're parked you choose which ones go with the report.

## What it is

| | |
|---|---|
| Encoder | MobileCLIP2-S0 (Apple, `dfndr2b` weights), frozen. Built for iPhone: 11 M parameters in the image tower. |
| Head | One linear layer: a logistic-regression probe trained on our images, blended with MobileCLIP's zero-shot text classifier (`alpha` = 0.1). The text prompts help classes with few photos, mainly fallen trees. |
| Classes | `clear_road`, `snow_ice`, `animal`, `fallen_tree`, `pothole`, `debris` |
| Hazard score | 1 − P(clear_road) |
| On device | `ios/Runner/HazardFrameScorer.mlpackage`: Core ML, FP16, 23 MB, input 256×256 image. Outputs `probs` [6] and `embedding` [512] (used to skip near-duplicate frames). |

## Results (v2, held-out 20%, 753 images)

| Metric | Value |
|---|---|
| 6-class accuracy | 86.7% |
| Mean per-class recall | 89.8% |
| Hazard vs clear road, ROC AUC | 0.962 |
| At the app's threshold (0.78): hazards caught | 86.9% |
| At the app's threshold: clear-road frames wrongly flagged | 10.1% |

Per-class recall: clear road 81%, snow/ice 87%, animal 94%, fallen tree 91%
(only 11 test images), pothole 97%, debris 88%. Full numbers are in
`results/metrics.json` and `results/confusion.txt`. The main confusion is
clear road vs snow. BDD's weather labels describe the sky, not the road
surface, so some "snowy" frames show a clear road.

**End-to-end check.** A synthetic 60 s drive was built from images the model
never saw: BDD validation-split frames with a slow zoom, simulated blur, and
two fresh iNaturalist roadkill photos. `frame_picker.py` returned 4 frames.
All 4 were real hazards (both roadkill segments and the snow segment), and
none were clear road.

### Known limits (be honest in the demo)

- **Roadkill photos are close-ups.** iNaturalist photos are taken on foot, not
  from a dashcam 50 m away. Far-away carcasses will score lower. A few
  recorded drives past real roadkill would help most.
- **Fallen trees: 53 images.** Wikimedia Commons and Openverse rate-limited
  this network. Add a Kaggle or Roboflow set with `fetch_data.py --kaggle
  owner/dataset:fallen_tree` once a Kaggle token is saved as a network secret.
- Validation images come from the same sources as training. Real phone
  footage (windshield glare, mounts, night) will be harder. Field-test it.

## Data (3,761 images)

| Source | Classes | Images | Licence |
|---|---|---|---|
| BDD100K weather (`dronefreak/BDD100K-Weather-Classification`) | clear road, snow | 2,089 | BDD100K licence, non-commercial |
| iNaturalist, "Alive or Dead = Dead" observations | animal | 575 | CC0 / CC BY / CC BY-NC (per photo) |
| RSCD road-surface set (`rezzzq/RSCD-1million`) | clear road, snow/ice, pothole | 516 | MIT |
| SegmentMeIfYouCan RoadAnomaly21 / RoadObstacle21 | animal, debris, fallen tree | 483 | research use, see dataset licence |
| Roboflow potholes (`keremberke/pothole-segmentation`) | pothole | 80 | CC BY 4.0 |
| Wikimedia Commons | fallen tree | 18 | CC BY / CC BY-SA (per file) |

`results/manifest.csv` lists every image with its source, licence and the
photographer's attribution. Use it for credits. The BDD and CC BY-NC parts
make this model **non-commercial**, which is fine for the Solve-A-Thon.
Retrain without them before any commercial use.

## Reproduce

```bash
python -m venv .venv && . .venv/bin/activate
pip install -r requirements.txt
python fetch_data.py --out DATA --per-class 500           # all sources
python fetch_data.py --out DATA --per-class 1350 --only bdd potholes  # v2 adds more dashcam frames
python train.py --data DATA --out runs/v2                 # ~20 min on 4 CPUs
python export_coreml.py --head runs/v2/head.npz --out ../ios/Runner/HazardFrameScorer.mlpackage
python frame_picker.py some_drive.mp4 --head runs/v2/head.npz --out picks/
```

After retraining, copy `hazard_threshold` from `metrics.json` into
`FramePickerRules.hazardThreshold` in `lib/models/video_frames.dart`.

## How frames are picked

This is the same in `frame_picker.py` and `lib/models/video_frames.dart`
(unit-tested in `test/video_frames_test.dart`):

1. Sample the clip at 2 frames per second (120 frames per minute).
2. Score each frame: hazard probability, likely class, and sharpness
   (variance of the Laplacian).
3. quality = hazard × (0.6 + 0.4 × sharpness rank within the clip).
4. Best first. Skip a frame within 2 s of one already picked, or one that
   looks the same (embedding cosine > 0.92). Keep up to 8 above the
   threshold.
5. If nothing passes, return the 3 sharpest frames marked "not sure", so the
   driver still has something to choose from.
6. The report is pinned to the GPS point where the best frame was taken, and
   its type is set from the frames, unless the driver named it.

Nothing leaves the phone until the driver submits, and only the frames they
picked are attached. The video has no audio track.
