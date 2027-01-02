# Road-hazard frame scorer

The model behind **Record Road Video**. You say "Hey Siri, record the road with
Clear Roads", the phone records one minute through the windshield, and this
model scans the clip on the phone. It offers you the frames that best show a
hazard, and once you're parked you choose which ones go with the report.

## What it is

| | |
|---|---|
| Encoder | MobileCLIP2-S0 (Apple, `dfndr2b` weights), frozen. Built for iPhone: 11 M parameters in the image tower. |
| Head | One linear layer: a logistic-regression probe trained on our images, blended with MobileCLIP's zero-shot text classifier (`alpha` = 0.1). The text prompts help the classes with the fewest photos. |
| Classes | `clear_road`, `snow_ice`, `animal`, `fallen_tree`, `pothole`, `debris` |
| Hazard score | 1 − P(clear_road) |
| On device | `ios/Runner/HazardFrameScorer.mlpackage`: Core ML, FP16, 23 MB, input 256×256 image. Outputs `probs` [6] and `embedding` [512] (used to skip near-duplicate frames). |

## Results (v3, held-out 20%, 1,362 images)

| Metric | v2 (open data only) | **v3 (+ Kaggle)** |
|---|---|---|
| 6-class accuracy | 86.7% | **89.2%** |
| Hazard vs clear road, ROC AUC | 0.962 | **0.972** |
| Hazards caught at the app's threshold | 86.9% (at 0.78) | **91.3%** (at 0.73) |
| Clear-road frames wrongly flagged | 10.1% | 10.2% |
| Fallen-tree recall | 91% (11 test images) | **95.5% (220 test images)** |

v3 per-class recall: clear road 82%, snow/ice 89%, animal 92%, fallen tree
96%, pothole 97%, debris 94%. The threshold is set so that about 10% of
clear-road frames pass (`train.py --max-false-alarm`). Going stricter trades
recall for fewer false alarms: 0.80 gives 8% false alarms and 89% recall
(`results/metrics.json`, `results/confusion.txt`). Before splitting, 740
near-identical images were removed (cosine > 0.97, e.g. the same photo in two
Kaggle sets), so no copy sits in both train and validation. The main
confusion is still clear road vs snow. BDD's weather labels describe the sky,
not the road, so some "snowy" frames show a clear road.

**End-to-end check.** Two synthetic 60 s drives were built from images the
model never saw: BDD validation-split frames with a slow zoom and simulated
blur, fresh iNaturalist roadkill, and unused fallen-tree photos from the
Kaggle test split. `frame_picker.py` found every hazard segment:

| Drive | Hazards in the drive | v2 found | v3 found | Wrong picks (v3) |
|---|---|---|---|---|
| 1 | 2 roadkill, snow | all 3 | all 3 | 1 (night street as "snow", ranked last) |
| 2 | 2 fallen trees, 2 roadkill, snow | 4 of 5 (missed a tree) | **all 5** | 1 (same night street, ranked last) |

### Known limits (be honest in the demo)

- **Night.** A dark city street can score as snow. It lands at the bottom of
  the list, but it is there. More night clear-road footage would fix it.
- **Debris** has the fewest images (about 340): boxes, bags and tyres from
  RoadObstacle21.
- **Roadkill from a distance.** The Kaggle animals-on-road set adds dashcam
  views of animals near and far, but those animals are alive. Recording a few
  drives past real roadkill would still help most.
- Validation images come from the same sources as training. Real phone
  footage (windshield glare, mounts, night) will be harder. Field-test it.

## Data (7,547 images; 6,807 after removing near-duplicates)

| Source | Classes | Images | Licence |
|---|---|---|---|
| BDD100K weather (`dronefreak/BDD100K-Weather-Classification`, Hugging Face) | clear road, snow | 2,089 | BDD100K licence, non-commercial |
| Kaggle `saksham07gupta/road-obstacledebris-detection` (fallen_tree boxes) | fallen tree | 800 | CC BY 4.0 |
| Kaggle `ahmedhamed11/animals-on-road-image-classification-dataset` | animal, clear road | 1,060 | MIT |
| Kaggle `saadkhan0/road-conditionalert-dataset` | pothole, clear road | 750 | Apache 2.0 |
| Kaggle `dalviashish/civic-issues-multimodal-dataset` | fallen tree, pothole | 600 | CC BY-SA 4.0 |
| Kaggle `nanodass/saint-petersburg-road-scenes-dataset` (winter / spring dashcam) | snow, clear road | 574 | CC BY 4.0 |
| iNaturalist, "Alive or Dead = Dead" observations | animal | 575 | CC0 / CC BY / CC BY-NC (per photo) |
| RSCD road-surface set (`rezzzq/RSCD-1million`) | clear road, snow/ice, pothole | 516 | MIT |
| SegmentMeIfYouCan RoadAnomaly21 / RoadObstacle21 | animal, debris, fallen tree | 483 | research use, see dataset licence |
| Roboflow potholes (`keremberke/pothole-segmentation`) | pothole | 80 | CC BY 4.0 |
| Wikimedia Commons | fallen tree | 20 | CC BY / CC BY-SA (per file) |

Each Kaggle set was checked by eye before use, and some folders were left
out: litter piles (not debris in the lane), and a "blocked road" folder that
mixes trees, rockfall, barriers and signs. `KAGGLE_SETS` in `fetch_data.py`
lists exactly which folders map to which class.

`results/manifest.csv` lists every image with its source, licence and the
photographer's attribution. Use it for credits. The BDD and CC BY-NC parts
make this model **non-commercial**, which is fine for the Solve-A-Thon.
Retrain without them before any commercial use.

## Reproduce

```bash
python -m venv .venv && . .venv/bin/activate
pip install -r requirements.txt
python fetch_data.py --out DATA --per-class 500           # all sources
python fetch_data.py --out DATA --per-class 1350 --only bdd potholes  # more dashcam frames
python fetch_data.py --out DATA --only kaggle              # needs a Kaggle API token (below)
python train.py --data DATA --out runs/v3                 # ~30 min on 4 CPUs, embeddings cached
python export_coreml.py --head runs/v3/head.npz --out ../ios/Runner/HazardFrameScorer.mlpackage
python frame_picker.py some_drive.mp4 --head runs/v3/head.npz --out picks/
```

**Kaggle token:** on kaggle.com go to Settings, then API, then Generate New Token.
Save the token as a network secret for `www.kaggle.com` (Bearer) in the
cloud environment, or pass it as `Authorization: Bearer …` when running
locally. It never goes in this repo.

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
