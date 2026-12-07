# Türkçe radyoloji dikte — faster-whisper, sadece CPU, model imaja gömülü (çalışırken internete gerek yok).
FROM python:3.11-slim

ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
ARG DIKTE_MODEL=large-v3-turbo
ENV DIKTE_MODEL=${DIKTE_MODEL} DIKTE_MODEL_DIR=/models

# espeak-ng sadece derleme testinde örnek Türkçe ses üretmek için
RUN apt-get update \
 && apt-get install -y --no-install-recommends espeak-ng \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

# Modeli derleme sırasında indir (~1.6 GB). Çalışırken dışarıya bağlanmaz.
RUN python -c "import os; from faster_whisper.utils import download_model as d; m=os.environ['DIKTE_MODEL']; print(d(m, output_dir='/models/'+m))"

COPY server.py smoke_test.py bench.py ./
COPY static ./static

# Derleme sırasında gerçek dikte testi: model ya da ses çözücü çalışmazsa imaj HİÇ oluşmaz.
RUN python smoke_test.py

# /models root'a ait kalır (sadece okunur; 1.6 GB'lık katmanı chown ile kopyalamamak için)
RUN useradd -r -u 10001 app && mkdir -p /data && chown -R app:app /app /data && chmod -R a+rX /models
USER app
ENV HF_HUB_OFFLINE=1

EXPOSE 8000
CMD ["uvicorn", "server:app", "--host", "0.0.0.0", "--port", "8000", "--workers", "1"]
