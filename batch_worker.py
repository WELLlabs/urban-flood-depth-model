"""AWS Batch GPU worker: one video analysis.  python -m batch_worker <job_id>

Submitted by the web app (src/video_batch.py) when FLOOD_EXECUTOR=batch. It does NOT contain any
analysis code: it runs the app's own /predict_video route (web_app.py, unchanged) in local mode
through Flask's test client, on the GPU machine, then copies that route's output to S3:
  inputs/<job_id>/  ->  POST /predict_video  ->  results/<job_id>/result.json (+ annotated.webm)
Exit code != 0 marks the Batch job FAILED (Batch retries host failures only).

GPU: the config's EfficientNet device is switched to "cuda" when a GPU is present (a copy of
config/config.yaml via FLOOD_CONFIG_PATH; the repo file is unchanged). YOLO picks the GPU by
itself. The other evidence models load on CPU as in the existing code.
"""
from __future__ import annotations

import logging
import os
from pathlib import Path
import sys
import tempfile

logger = logging.getLogger("batch_worker")
MODELS_DIR = Path("models")


def use_gpu_config() -> None:
    import torch
    import yaml

    if not torch.cuda.is_available():
        logger.warning("No CUDA device visible: running on CPU")
        return
    source = Path(os.getenv("FLOOD_CONFIG_PATH", "config/config.yaml"))
    config = yaml.safe_load(source.read_text(encoding="utf-8"))
    config["inference"]["efficientnet_signal"]["device"] = "cuda"
    target = Path(tempfile.gettempdir()) / "flood-config-gpu.yaml"
    target.write_text(yaml.safe_dump(config, sort_keys=False), encoding="utf-8")
    os.environ["FLOOD_CONFIG_PATH"] = str(target)
    logger.info("GPU %s: EfficientNet on cuda (config %s)", torch.cuda.get_device_name(0), target)


def download_models() -> None:
    from src import video_batch

    client, bucket = video_batch.s3(), video_batch.bucket()
    count = 0
    for page in client.get_paginator("list_objects_v2").paginate(Bucket=bucket, Prefix="models/"):
        for item in page.get("Contents", []):
            key = item["Key"]
            if key.endswith("/"):
                continue
            target = MODELS_DIR / key[len("models/"):]
            target.parent.mkdir(parents=True, exist_ok=True)
            client.download_file(bucket, key, str(target))
            count += 1
    logger.info("Downloaded %s model file(s) from s3://%s/models/", count, bucket)


def run(job_id: str) -> None:
    from src import video_batch

    if not video_batch.JOB_ID.fullmatch(job_id):
        raise ValueError(f"invalid job id: {job_id!r}")
    spec = video_batch.get_json(f"inputs/{job_id}/spec.json")
    if spec is None:
        raise FileNotFoundError(f"inputs/{job_id}/spec.json missing")

    use_gpu_config()  # before the pipeline reads the config
    download_models()

    os.environ["FLOOD_EXECUTOR"] = "local"  # run the route's own analysis here, never resubmit
    import web_app  # the app's module, unchanged

    client, bucket = video_batch.s3(), video_batch.bucket()
    with tempfile.TemporaryDirectory() as work:
        video_path = Path(work) / Path(spec["input_key"]).name
        client.download_file(bucket, spec["input_key"], str(video_path))
        with open(video_path, "rb") as video, web_app.app.test_client() as http:
            response = http.post("/predict_video", content_type="multipart/form-data",
                                 data={"video": (video, spec["video_name"]),
                                       "skip_frames": str(spec["skip_frames"])})
    result = response.get_json(silent=True) or {}
    if response.status_code != 200:
        error = result.get("error") or f"/predict_video answered HTTP {response.status_code}"
        video_batch.put_json(f"results/{job_id}/error.json", {"error": error})
        raise RuntimeError(error)

    summary = result.get("summary", {})
    if summary.get("annotated_video_url"):  # the route wrote it under its own VIDEO_RUNS folder
        annotated = web_app.VIDEO_RUNS / summary["run_id"] / "annotated.webm"
        client.upload_file(str(annotated), bucket, f"results/{job_id}/annotated.webm",
                           ExtraArgs={"ContentType": "video/webm"})
    # Written last: its presence means "done" to the web app.
    video_batch.put_json(f"results/{job_id}/result.json", result)
    logger.info("Job %s done: %s frame(s) with depth", job_id, summary.get("frames_with_depth"))


def main() -> int:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    if len(sys.argv) != 2:
        print("usage: python -m batch_worker <job_id>", file=sys.stderr)
        return 2
    try:
        run(sys.argv[1])
    except Exception:
        logger.exception("Job %s failed", sys.argv[1])
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
