# Flood Depth Estimation (V6)

V6 is the only active prediction architecture. The old V5 pipeline lives in `legacy/` for reference and is never imported by inference.

Details: [MASTER KT](docs/MASTER_KT_HANDOVER.md) · [V6 entrypoint architecture](docs/V6_ENTRYPOINT_ARCHITECTURE.md) · [training guide](docs/MODEL_TRAINING_GUIDE.md) · [setup](docs/SETUP.md) · [S3 setup](docs/S3_SETUP.md)

## Layout

```
main.py                CLI: image | video | object | web
web_app.py             Flask UI + /api/v1/estimate
src/                   V6 inference and services (everything the app imports)
  v6_inference.py        shared entry: load_v6_rgb → create_v6_pipeline → v6_depth_payload
  v6_shadow_*.py         V6 pipeline and contracts
  efficientnet_depth_signal.py, water_region_detector.py, depth_regime_head.py
  v6_application_review.py, llm_judge.py   optional Gemini review
  v6_image_reporting.py, v6_video_input.py, s3_handler.py, object_detection.py
  api_service.py, pipeline.py, worker.py, storage.py, temporal_analysis.py, event_contract.py, middleware/
scripts/               V6 run/eval CLIs (run_v6_shadow_video, run_v6_shadow_comparison, evaluate_v6_future_template)
training/              Retraining: datasets, trainers, label prep, configs/, templates/
legacy/                V5 pipeline, old CLI, V5-dependent tools (reference only)
config/config.yaml     Runtime config (override with FLOOD_CONFIG_PATH)
models/                Weights, local only — see models/README.md
tests/                 pytest suite
docs/  reports/        Documentation and evidence
training_data/ flood_dataset/ evaluation_data/ test_images/   Data
```

## Run

```sh
pip install -r requirements.txt
python main.py image "<image_path>" --storage local
python main.py video "<video_path>" --storage local --output video_analysis.csv --skip-frames 1
python main.py web --host 127.0.0.1 --port 5000
```

## Test

```sh
pip install pytest
python -m pytest tests
```

The real-checkpoint smoke test runs only with `FLOOD_RUN_REAL_V6_PARITY=1`.

## Retrain

Run from the repo root (see [training guide](docs/MODEL_TRAINING_GUIDE.md)):

```sh
python -m training.train_water_aware --config config/config.yaml          # primary EfficientNet depth model
python training/train_candidate_depth_model.py                            # fine-tune a candidate
python training/train_no_water_guard.py                                   # guards / classifiers
python training/train_road_scene_classifier.py
python -m training.prepare_v6_training_dataset --manifest <csv> --output-dir <dir>
```

Training reads `config/config.yaml` (or `training/configs/candidate_training.yaml`) and writes new weights under `models/candidate/`. Point `config/config.yaml` at a new checkpoint to promote it.
