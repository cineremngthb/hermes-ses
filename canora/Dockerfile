# Canora Turkish TTS — sadece CPU, model imaja gömülü (çalışırken internete gerek yok).
FROM python:3.11-slim

ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 HF_HOME=/models

# espeak-ng: model kartına göre Türkçe fonemleyici için sistem genelinde gerekli
RUN apt-get update \
 && apt-get install -y --no-install-recommends espeak-ng \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY requirements.txt .
# CPU'ya özel torch: CUDA paketlerini indirmez (imaj GB'larca küçülür)
RUN pip install --no-cache-dir torch --index-url https://download.pytorch.org/whl/cpu \
 && pip install --no-cache-dir -r requirements.txt

# Model dosyalarını derleme sırasında indir
RUN python -c "from huggingface_hub import hf_hub_download as d; R='empiriolabsai/canora-turkish'; [print(d(R, f)) for f in ['g2p_tr.py','config.json','canora-turkish.pth','voices/elif.pt','voices/emre.pt']]"

COPY server.py .

# Derleme sırasında gerçek sentez testi: eksik bir bağımlılık varsa imaj HİÇ oluşmaz,
# çalışırken sürpriz hata çıkmaz.
COPY smoke_test.py .
RUN python smoke_test.py

RUN useradd -r -u 10001 app && chown -R app:app /models /app
USER app
ENV HF_HUB_OFFLINE=1

EXPOSE 8000
CMD ["uvicorn", "server:app", "--host", "0.0.0.0", "--port", "8000", "--workers", "1"]
