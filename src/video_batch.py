"""Video analysis on AWS Batch (GPU): job submission and status only. The analysis itself is the
app's own /predict_video route, which batch_worker.py runs unchanged on the GPU machine.

Used only when FLOOD_EXECUTOR=batch (the EC2 deployment); the default "local" mode keeps running
videos inside the web app exactly as before.

Data bucket layout (the IAM policies are scoped to these prefixes):
  inputs/<job_id>/input<ext>       uploaded video                (web writes, worker reads)
  inputs/<job_id>/spec.json        {"video_name", "skip_frames", "input_key"}
  inputs/<job_id>/submitted.json   {"batch_job_id"}              (web writes, web reads)
  results/<job_id>/result.json     /predict_video's JSON         (worker writes, web reads)
  results/<job_id>/annotated.webm  annotated video               (worker writes, browser streams)
  results/<job_id>/error.json      {"error"} if the route failed (worker writes, web reads)
  inputs/images/<image_id>/<name>  uploaded image (EC2 /predict keeps a copy; see archive_image)
  results/images/<image_id>/result.json, annotated.jpg   its analysis result
  models/                          weights, uploaded by hand     (worker reads)

Credentials: the EC2 instance role (web) and the Batch job role (worker); never static keys.
"""
from __future__ import annotations

import base64
import json
import logging
import os
from pathlib import Path
import re
import tempfile
import threading
from typing import Any
import uuid

logger = logging.getLogger("video_batch")
JOB_ID = re.compile(r"[0-9a-f]{32}")
WAITING = {"SUBMITTED", "PENDING", "RUNNABLE", "STARTING", "RUNNING"}


def executor() -> str:
    return os.getenv("FLOOD_EXECUTOR", "local").strip().lower()


def bucket() -> str:
    name = os.getenv("FLOOD_S3_BUCKET")
    if not name:
        raise RuntimeError("FLOOD_S3_BUCKET is not set")
    return name


def _region() -> str | None:
    return os.getenv("AWS_REGION") or os.getenv("AWS_DEFAULT_REGION")


def s3():
    import boto3
    return boto3.client("s3", region_name=_region())


def _batch():
    import boto3
    return boto3.client("batch", region_name=_region())


def put_json(key: str, value: dict[str, Any]) -> None:
    s3().put_object(Bucket=bucket(), Key=key, Body=json.dumps(value).encode(),
                    ContentType="application/json")


def get_json(key: str) -> dict[str, Any] | None:
    from botocore.exceptions import ClientError
    try:
        body = s3().get_object(Bucket=bucket(), Key=key)["Body"].read()
    except ClientError as exc:
        if exc.response.get("Error", {}).get("Code") in ("NoSuchKey", "404"):
            return None
        raise
    return json.loads(body)


def archive_image(image_name: str, image_bytes: bytes, output: dict[str, Any]) -> None:
    """Keep a copy of an analysed image and its result in the data bucket (EC2 only). Never raises."""
    try:
        image_id = uuid.uuid4().hex
        name = re.sub(r"[^A-Za-z0-9._-]", "_", image_name or "image")[-100:] or "image"
        client, bkt = s3(), bucket()
        client.put_object(Bucket=bkt, Key=f"inputs/images/{image_id}/{name}", Body=image_bytes)
        result = {k: v for k, v in output.items() if k != "annotated_image"}
        result.update(image_name=image_name, image_id=image_id)
        client.put_object(Bucket=bkt, Key=f"results/images/{image_id}/result.json",
                          Body=json.dumps(result, default=str).encode(), ContentType="application/json")
        annotated = output.get("annotated_image")
        if isinstance(annotated, str) and annotated.startswith("data:image/jpeg;base64,"):
            client.put_object(Bucket=bkt, Key=f"results/images/{image_id}/annotated.jpg",
                              Body=base64.b64decode(annotated.split(",", 1)[1]), ContentType="image/jpeg")
        logger.info("Image %s archived to s3://%s/inputs/images/%s/", name, bkt, image_id)
    except Exception as exc:  # the user's answer never depends on this copy
        logger.warning("Image archive to S3 failed (ignored): %s", exc)


def archive_image_async(image_name: str, image_bytes: bytes, output: dict[str, Any]) -> None:
    """Background copy; only when FLOOD_EXECUTOR=batch (the EC2 deployment), a no-op on laptops."""
    if executor() != "batch":
        return
    threading.Thread(target=archive_image, args=(image_name, image_bytes, dict(output)), daemon=True).start()


def submit_video(job_id: str, local_path: str, suffix: str, video_name: str, skip_frames: int) -> str:
    """Upload the video + spec, submit the Batch job; returns the Batch job id."""
    input_key = f"inputs/{job_id}/input{suffix}"
    s3().upload_file(local_path, bucket(), input_key)
    put_json(f"inputs/{job_id}/spec.json",
             {"video_name": video_name, "skip_frames": skip_frames, "input_key": input_key})
    response = _batch().submit_job(
        jobName=f"flood-video-{job_id}",
        jobQueue=os.environ["FLOOD_BATCH_JOB_QUEUE"],
        jobDefinition=os.environ["FLOOD_BATCH_JOB_DEFINITION"],  # name = latest revision
        parameters={"job_id": job_id},
    )
    put_json(f"inputs/{job_id}/submitted.json", {"batch_job_id": response["jobId"]})
    return response["jobId"]


def video_status(job_id: str) -> dict[str, Any]:
    """{"status": SUBMITTED|PENDING|RUNNABLE|STARTING|RUNNING|SUCCEEDED|FAILED|UNKNOWN, ...}"""
    result = get_json(f"results/{job_id}/result.json")
    if result is not None:
        return {"status": "SUCCEEDED", "result": result}
    error = get_json(f"results/{job_id}/error.json")
    if error is not None:
        return {"status": "FAILED", "reason": error.get("error")}
    submitted = get_json(f"inputs/{job_id}/submitted.json")
    if submitted is None:
        return {"status": "UNKNOWN"}
    jobs = _batch().describe_jobs(jobs=[submitted["batch_job_id"]]).get("jobs", [])
    if not jobs:
        return {"status": "UNKNOWN"}
    job = jobs[0]
    status = job.get("status", "UNKNOWN")
    if status == "SUCCEEDED":  # finished, result.json not visible yet
        status = "RUNNING"
    return {"status": status, "reason": job.get("statusReason")}


def annotated_video_url(job_id: str, expires_seconds: int = 3600) -> str:
    """Short-lived signed link to the annotated WebM (the browser downloads it from S3)."""
    return s3().generate_presigned_url(
        "get_object", Params={"Bucket": bucket(), "Key": f"results/{job_id}/annotated.webm"},
        ExpiresIn=expires_seconds)


# --- Flask helpers used by web_app.py (keeps the app's own code unchanged) -----------------------

def submit_upload(video_file, skip_frames: int):
    """/predict_video in batch mode: send the upload to a GPU job, answer 202 {job_id}."""
    from flask import jsonify

    job_id = uuid.uuid4().hex
    suffix = Path(video_file.filename).suffix.lower()
    with tempfile.TemporaryDirectory() as work:
        local_path = Path(work) / ("input" + suffix)
        video_file.save(local_path)
        try:
            batch_job_id = submit_video(job_id, str(local_path), suffix, video_file.filename, skip_frames)
        except Exception as exc:
            logger.exception("Video job submission failed")
            return jsonify({"error": f"Could not start the video job: {exc}"}), 500
    logger.info("Video %s submitted as job %s (Batch %s)", video_file.filename, job_id, batch_job_id)
    return jsonify({"job_id": job_id, "status": "SUBMITTED"}), 202


def status_response(job_id: str):
    """/video_jobs/<job_id>: the job state; when done, /predict_video's JSON with an S3 video link."""
    from flask import abort, jsonify

    if not JOB_ID.fullmatch(job_id):
        abort(404)
    try:
        status = video_status(job_id)
    except Exception as exc:
        logger.exception("Video job status failed")
        return jsonify({"status": "UNKNOWN", "error": str(exc)}), 500
    if status["status"] == "SUCCEEDED":
        result = status["result"]
        summary = result.get("summary", {})
        # The route's local /video_runs/... link points at the GPU machine: serve the S3 copy instead.
        summary["annotated_video_url"] = (annotated_video_url(job_id)
                                          if summary.get("annotated_video_url") else None)
        return jsonify({"status": "SUCCEEDED", **result})
    if status["status"] == "FAILED":
        return jsonify({"status": "FAILED", "error": status.get("reason") or "Video job failed"})
    if status["status"] in WAITING:
        return jsonify({"status": status["status"]})
    return jsonify({"status": "UNKNOWN", "error": "Unknown video job"}), 404
