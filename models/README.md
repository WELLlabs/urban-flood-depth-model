# Model weights

Weights are **local only**: `*.pth` / `*.pt` are git-ignored. Copy them in by hand.

## Used by V6 inference (paths set in `config/config.yaml`)

| File | Role |
| --- | --- |
| `candidate/best_flood_model_water_aware_hardneg.pth` | Primary EfficientNet-B0 depth model (owns the prediction) |
| `candidate/no_water_guard_teammate_augmented.pth` | No-water guard (evidence) |
| `candidate/wet_road_no_water_guard_test0916.pth` | Wet-road guard (evidence) |
| `candidate/road_scene_classifier_4class_shallow_v2.pth` | Road-scene classifier (evidence) |
| `candidate/depth_regime_classifier_v6_targeted_conservative.pt` | Depth-regime classifier (evidence) |
| `yolov8n.pt` | YOLO object detection (evidence) |

## Used for retraining

- `best_flood_model_water_aware.pth`: base checkpoint for `training/train_candidate_depth_model.py` / `training/train_water_aware.py`.

## `legacy/`

Weights only the V5 pipeline (`legacy/`) or nothing at all loads. Kept for reference.

Inspect untrusted checkpoints with `torch.load(path, map_location="cpu", weights_only=True)`.
