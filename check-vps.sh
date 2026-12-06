#!/usr/bin/env bash
# Kurmadan ÖNCE çalıştır: VPS'in Canora'yı Hermes'i yavaşlatmadan taşıyabilir mi?
# Hiçbir şey kurmaz, değiştirmez; sadece okur.
set -u
cores=$(nproc 2>/dev/null || echo 1)
mem_total=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
mem_avail=$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo)
swap_used=$(awk '/SwapTotal/ {t=$2} /SwapFree/ {f=$2} END {print int((t-f)/1024)}' /proc/meminfo)
disk_free=$(df -BG --output=avail / | tail -1 | tr -dc '0-9')
load=$(cut -d' ' -f1-3 /proc/loadavg)

echo "================ VPS DURUMU ================"
echo "İşlemci çekirdeği : $cores"
echo "Bellek (toplam)   : ${mem_total} MB"
echo "Bellek (boş)      : ${mem_avail} MB"
echo "Swap kullanımı    : ${swap_used} MB"
echo "Disk (boş, /)     : ${disk_free} GB"
echo "Yük ort. 1/5/15dk : $load"
if command -v docker >/dev/null; then
  echo
  echo "Şu an çalışan konteynerler (işlemci/bellek):"
  docker stats --no-stream --format '  {{.Name}}: CPU {{.CPUPerc}}, RAM {{.MemUsage}}' 2>/dev/null
fi

echo
echo "================ DEĞERLENDİRME ================"
ok=1
if [ "$mem_avail" -lt 1800 ]; then
  echo "BELLEK: YETERSİZ — Canora ~1.5 GB ister, boş ${mem_avail} MB."
  echo "  -> Canora kurma. Edge'i dene (./test-edge.sh): neredeyse sıfır kaynak kullanır."
  ok=0
elif [ "$mem_avail" -lt 3000 ]; then
  echo "BELLEK: SINIRDA — kurulabilir ama video izlemediğinde durdurmak iyi olur:"
  echo "  docker compose stop canora   /   docker compose start canora"
else
  echo "BELLEK: RAHAT."
fi
if [ "$swap_used" -gt 300 ]; then
  echo "SWAP: Sistem şimdiden swap kullanıyor (${swap_used} MB) — bellek zaten dar."
  ok=0
fi
if [ "$cores" -le 1 ]; then
  echo "İŞLEMCİ: TEK ÇEKİRDEK — izlerken dashboard'lar belirgin yavaşlar. Edge daha uygun."
  ok=0
elif [ "$cores" -eq 2 ]; then
  echo "İŞLEMCİ: 2 ÇEKİRDEK — izlerken dashboard'lar hafif yavaşlayabilir."
  echo "  Öneri: .env içine CANORA_CPUS=1.0 ve CANORA_THREADS=1 yaz."
else
  echo "İŞLEMCİ: ${cores} ÇEKİRDEK — rahat, Canora en fazla 2 çekirdek kullanır."
fi
if [ "${disk_free:-0}" -lt 6 ]; then
  echo "DİSK: Az (${disk_free} GB). Canora imajı birkaç GB tutar."
  ok=0
fi
echo
[ "$ok" -eq 1 ] && echo "SONUÇ: Canora kurulabilir -> ./setup.sh canora" \
                || echo "SONUÇ: Yukarıdaki uyarılara bak; önce ./test-edge.sh dene."
