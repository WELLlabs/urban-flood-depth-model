# Urban Flood Depth web app (web_app.py: UI + /predict + /api/v1/*) for the shared EC2.
# Built ON the EC2 by docker compose (deployment/codedeploy). CPU inference only, as set in
# config/config.yaml (device: "cpu"). Model weights are NOT in the image: they are mounted
# read-only at /app/models from s3://<data-bucket>/models/.
FROM python:3.11-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    HF_HOME=/opt/hf \
    MPLCONFIGDIR=/tmp/matplotlib \
    YOLO_CONFIG_DIR=/app/reports/.ultralytics

# OpenCV runtime libraries (ultralytics also pulls the non-headless opencv-python).
RUN apt-get update \
 && apt-get install -y --no-install-recommends libglib2.0-0 libgl1 libgomp1 curl \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /app

# CPU-only PyTorch wheels first (the default wheels bundle ~2 GB of CUDA the host cannot use);
# requirements.txt then finds torch/torchvision already satisfied.
COPY requirements.txt .
RUN pip install --index-url https://download.pytorch.org/whl/cpu torch==2.2.1 torchvision==0.17.1 \
 && pip install -r requirements.txt gunicorn==22.0.0

# src/v6_inference.py loads Depth-Anything with local_files_only=True: put it in the HF cache now.
RUN python -c "from huggingface_hub import snapshot_download; snapshot_download('depth-anything/Depth-Anything-V2-Small-hf')" \
 && python -c "import transformers" # one-time HF cache migration now, while /opt/hf is writable

COPY . .

# Non-root; data/ (SQLite) and reports/ (video runs, ultralytics settings) are writable volumes.
RUN useradd --system --uid 10001 --home-dir /app app \
 && mkdir -p data reports logs \
 && chown -R app:app data reports logs
USER app

EXPOSE 5000
# One worker: each worker loads every model into RAM. Threads serve the UI while a request runs;
# long timeout for video analysis (/predict_video is synchronous).
CMD ["gunicorn", "--bind", "0.0.0.0:5000", "--workers", "1", "--threads", "4", "--timeout", "3600", "--access-logfile", "-", "web_app:app"]
