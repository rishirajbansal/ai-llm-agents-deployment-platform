FROM python:3.12-slim
RUN useradd --uid 10001 --create-home sync
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY sync_weights.py .
# Runs as root on purpose: it writes to a host bind mount (/opt/models) owned by root.
ENTRYPOINT ["python", "/app/sync_weights.py"]
