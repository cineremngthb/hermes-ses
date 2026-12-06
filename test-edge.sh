#!/usr/bin/env bash
# ADIM 1 — Hiçbir şey kurmadan: Microsoft bu VPS'in IP'sine ses veriyor mu?
# Geçici bir konteynerde edge-tts çalıştırır, iş bitince konteyner silinir.
set -u
echo "Edge TTS bu sunucudan test ediliyor (Emel + Ahmet)..."
docker run --rm python:3.12-slim sh -c '
  pip install -q --disable-pip-version-check -U edge-tts >/dev/null 2>&1 || { echo "pip kurulamadı"; exit 2; }
  ok=0
  for v in tr-TR-EmelNeural tr-TR-AhmetNeural; do
    if edge-tts --voice "$v" --text "Merhaba, bu bir ses testidir." --write-media /tmp/t.mp3 >/dev/null 2>&1 \
       && [ "$(stat -c %s /tmp/t.mp3 2>/dev/null || echo 0)" -gt 2000 ]; then
      echo "  $v: CALISIYOR ($(stat -c %s /tmp/t.mp3) bayt)"; ok=$((ok+1))
    else
      echo "  $v: SES YOK"
    fi
    rm -f /tmp/t.mp3
  done
  [ "$ok" -gt 0 ] && exit 0 || exit 1
'
rc=$?
echo
if [ "$rc" -eq 0 ]; then
  echo "SONUÇ: Edge bu VPS'te çalışıyor -> ./setup.sh edge"
else
  echo "SONUÇ: Microsoft bu VPS IP'sini engelliyor (datacenter IP'lerinde yaygın) -> ./setup.sh piper"
fi
