FROM python:3.12-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY sync_weights.py .
# Runs as root on purpose: it writes to a host bind mount (/opt/models) owned by root, so no extra user is
# created (the Debian base image already has a system account named "sync").
ENTRYPOINT ["python", "/app/sync_weights.py"]
