FROM python:3.13-slim

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir --require-hashes -r requirements.txt
COPY poller.py .

USER 1000:1000
ENTRYPOINT ["python", "-u", "poller.py"]
