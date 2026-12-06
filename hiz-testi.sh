#!/usr/bin/env bash
# Canora'nın bu sunucudaki gerçek ses üretim hızını ölçer. Hiçbir ayarı değiştirmez.
# Gerçek zamandan HIZLI olmalı; değilse dublaj cümlelere yetişemez.
cd "$(dirname "$0")" || exit 1
set -a; . ./.env; set +a
U="https://$TTS_DOMAIN/canora"; A="Authorization: Bearer $TTS_TOKEN"
echo "Ayar: CANORA_THREADS=${CANORA_THREADS:-2}, CANORA_CPUS=${CANORA_CPUS:-2.0}"
echo "Model uyandırılıyor..."
for i in $(seq 1 30); do
  curl -sk -o /dev/null -X POST "$U/v1/warmup" -H "$A"
  curl -sk "$U/health" | grep -q '"ready":true' && break
  sleep 2
done
n=0
for t in "Kısa bir test cümlesi." \
         "Bu, ortalama uzunlukta bir Türkçe altyazı cümlesidir ve birkaç saniye sürer." \
         "Bu daha uzun bir örnek, videolarda bazen iki üç satırlık altyazılar birleşir ve tek seferde seslendirilir, bu yüzden hız önemlidir."; do
  n=$((n+1))
  s=$(date +%s.%N)
  bytes=$(curl -sk -X POST "$U/v1/audio/speech" -H "$A" -H 'Content-Type: application/json' \
    -d "{\"input\":\"$t Deneme $n $RANDOM.\",\"voice\":\"elif\"}" -o /tmp/hiz.mp3 -w '%{size_download}')
  e=$(date +%s.%N)
  awk -v b="$bytes" -v s="$s" -v e="$e" 'BEGIN{
    dur=b*8/64000; took=e-s;
    if (dur < 0.3) { print "  HATA: ses gelmedi"; exit }
    printf "  %.1f sn ses -> %.1f sn icinde uretildi: %s\n", dur, took, (took<dur ? "gercek zamandan HIZLI" : "gercek zamandan YAVAS") }'
done
