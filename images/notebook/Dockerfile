# Stage 1: install the packages
FROM python:3.13-slim AS builder

RUN python -m venv /opt/venv
ENV PATH="/opt/venv/bin:$PATH"

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

# Stage 2: the image that runs
FROM python:3.13-slim

ENV PATH="/opt/venv/bin:$PATH" \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    SHELL=/bin/bash

RUN useradd --create-home --uid 1000 --gid 100 --shell /bin/bash jovyan

COPY --from=builder /opt/venv /opt/venv
COPY s3-quickstart.ipynb /opt/examples/s3-quickstart.ipynb

USER 1000
WORKDIR /home/jovyan

EXPOSE 8888

HEALTHCHECK --interval=30s --timeout=5s --start-period=20s \
  CMD python -c "import urllib.request; urllib.request.urlopen('http://localhost:8888/api')"

  CMD ["jupyter", "lab", "--ip=0.0.0.0", "--port=8888", "--no-browser"]