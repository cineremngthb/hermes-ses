#!/usr/bin/env bash
# Hermes ses kapısını kur. Kullanım:  ./setup.sh canora   |   ./setup.sh dikte   |   ./setup.sh canora dikte
# Sunucuda Traefik varsa ona bağlanır (Caddy kurmaz); yoksa Caddy ile HTTPS açar.
# Hermes'e ve diğer konteynerlere dokunmaz.
set -euo pipefail
cd "$(dirname "$0")"

if [ "$#" -eq 0 ]; then
  echo "Kullanım: ./setup.sh canora | ./setup.sh dikte | ./setup.sh canora dikte"
  exit 1
fi
WANT=("$@")
for p in "${WANT[@]}"; do
  case "$p" in canora|dikte|edge|piper) ;; *) echo "Bilinmeyen profil: $p (canora, dikte, edge, piper)"; exit 1 ;; esac
done
has() { printf '%s\n' "${WANT[@]}" | grep -qx "$1"; }

# ---------- 1) Traefik var mı? ----------
TRAEFIK="$(docker ps --format '{{.Names}} {{.Image}}' | awk '$2 ~ /(^|\/)traefik(:|$)/ {print $1; exit}')"
MODE="caddy"
if [ -n "$TRAEFIK" ]; then
  MODE="traefik"
  TCMD="$(docker inspect "$TRAEFIK" --format '{{json .Config.Entrypoint}} {{json .Config.Cmd}} {{json .Args}}')"
  RESOLVER="$(printf '%s' "$TCMD" | grep -o 'certificatesresolvers\.[A-Za-z0-9_-]*\.' | head -1 | cut -d. -f2 || true)"
  if printf '%s' "$TCMD" | grep -q 'entrypoints\.websecure\.'; then
    ENTRY="websecure"
  else
    ENTRY="$(printf '%s' "$TCMD" | grep -o 'entrypoints\.[A-Za-z0-9_-]*\.address=:443' | head -1 | cut -d. -f2 || true)"
  fi
  RESOLVER="${RESOLVER:-letsencrypt}"; ENTRY="${ENTRY:-websecure}"
  NETMODE="$(docker inspect "$TRAEFIK" --format '{{.HostConfig.NetworkMode}}')"
  echo "Traefik bulundu: $TRAEFIK (ağ: $NETMODE, giriş: $ENTRY, sertifika: $RESOLVER)"
  echo "-> Caddy kurulmayacak, servisler mevcut Traefik'e bağlanacak."

  # Traefik host ağında değilse servisleri Traefik'in ağına da bağla (override dosyası).
  # İki servis de hep yazılır: biri kurulurken diğerinin bağlantısı kaybolmasın.
  if [ "$NETMODE" != "host" ]; then
    TNET="$(docker inspect "$TRAEFIK" --format '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}' | awk '{print $1}')"
    cat > docker-compose.override.yml <<EOF
# setup.sh tarafından üretildi: Canora ve dikteyi Traefik'in ağına bağlar.
services:
  canora:
    networks: [default, traefiknet]
    labels:
      - "traefik.docker.network=$TNET"
  dikte:
    networks: [default, traefiknet]
    labels:
      - "traefik.docker.network=$TNET"
networks:
  traefiknet:
    external: true
    name: $TNET
EOF
    echo "-> Servisler Traefik ağına ($TNET) de bağlanacak."
  else
    rm -f docker-compose.override.yml
  fi

  KEEP=()
  for p in "${WANT[@]}"; do
    case "$p" in canora|dikte) KEEP+=("$p") ;; *) echo "Not: Traefik modunda '$p' bağlanmıyor; atlandı." ;; esac
  done
  WANT=("${KEEP[@]}")
  [ "${#WANT[@]}" -gt 0 ] || { echo "Kurulacak servis kalmadı."; exit 1; }
fi

# ---------- 2) .env: token + alan adı ----------
if [ ! -f .env ]; then
  TOKEN="$(openssl rand -hex 24)"
  IP="$(curl -fsS --max-time 10 https://api.ipify.org || true)"
  if [ -z "$IP" ]; then echo "Sunucu IP'si bulunamadı; .env içine TTS_DOMAIN'i elle yaz."; exit 1; fi
  DOMAIN=""
  # Hostinger alt alan adı bu sunucuya çıkıyorsa onu kullan (Hermes de böyle yayınlanıyor)
  CAND="tts.$(hostname).hstgr.cloud"
  if getent hosts "$CAND" | awk '{print $1}' | grep -qx "$IP"; then DOMAIN="$CAND"; fi
  # Yoksa sslip.io: alan adı satın almadan IP'ye HTTPS sertifikası
  [ -n "$DOMAIN" ] || DOMAIN="tts.${IP//./-}.sslip.io"
  printf 'TTS_DOMAIN=%s\nTTS_TOKEN=%s\n' "$DOMAIN" "$TOKEN" > .env
  chmod 600 .env
  echo ".env oluşturuldu (izin 600). Adres: $DOMAIN"
fi
if [ "$MODE" = "traefik" ]; then
  grep -q '^TRAEFIK_ENTRY=' .env    || echo "TRAEFIK_ENTRY=$ENTRY" >> .env
  grep -q '^TRAEFIK_RESOLVER=' .env || echo "TRAEFIK_RESOLVER=$RESOLVER" >> .env
fi
# Not: Canora en fazla 2 çekirdek kullanır ama işlemci önceliği düşüktür (cpu_shares 256):
# yarışma olursa Hermes ve dashboard'lar önce gelir. 1 çekirdekle sınırlamak sesi gerçek
# zamanın altına düşürüp dublajı yetiştiremiyordu (KVM 2'de ölçüldü).
set -a; . ./.env; set +a

# ---------- 3) Caddy modunda port kontrolü ----------
PROFILES=()
for p in "${WANT[@]}"; do PROFILES+=(--profile "$p"); done
if [ "$MODE" = "caddy" ]; then
  if command -v ss >/dev/null && ss -ltn '( sport = :443 or sport = :80 )' | grep -q LISTEN; then
    if ! docker compose ps caddy 2>/dev/null | grep -q caddy; then
      echo "DUR: 80/443 başka bir servis tarafından kullanılıyor ve bu bir Traefik değil."
      echo "Hiçbir şey değiştirilmedi. Bu çıktıyı Claude'a gönder."
      exit 1
    fi
  fi
  PROFILES+=(--profile caddy)
fi

# ---------- 4) Bellek kontrolü ----------
if has canora; then
  avail_mb=$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)
  if [ "$avail_mb" -gt 0 ] && [ "$avail_mb" -lt 2000 ]; then
    echo "UYARI: Boş bellek ${avail_mb} MB. Canora ~1.5 GB ister."
    read -r -p "Yine de devam edilsin mi? [e/H] " ans
    [ "${ans:-H}" = "e" ] || exit 1
  fi
  echo
  echo "Canora derleniyor: model indirilir, iki ses derleme sırasında gerçekten test edilir."
  echo "İlk derleme 5-15 dakika sürebilir. Bekle..."
fi

if has dikte; then
  avail_mb=$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)
  disk_gb=$(df -Pk . | awk 'NR==2 {print int($4/1048576)}')
  echo "Boş bellek: ${avail_mb} MB, boş disk: ${disk_gb} GB"
  if [ "$avail_mb" -gt 0 ] && [ "$avail_mb" -lt 2500 ]; then
    echo "UYARI: Dikte modeli çalışırken ~1.5-2 GB ister; şu an boş bellek ${avail_mb} MB."
    read -r -p "Yine de devam edilsin mi? [e/H] " ans
    [ "${ans:-H}" = "e" ] || exit 1
  fi
  if [ "${disk_gb:-0}" -lt 6 ]; then
    echo "DUR: Diskte ${disk_gb} GB boş yer var; dikte imajı için en az 6 GB gerekli. Hiçbir şey değiştirilmedi."
    exit 1
  fi
  echo
  echo "Dikte derleniyor: konuşma tanıma modeli (~1.6 GB) indirilir ve derleme sırasında"
  echo "Türkçe bir örnek sesle gerçekten test edilir. İlk derleme 10-25 dakika sürebilir. Bekle..."
fi

if has piper; then
  mkdir -p voices
  for v in fettah fahrettin dfki; do
    for ext in onnx onnx.json; do
      f="voices/tr_TR-$v-medium.$ext"
      [ -s "$f" ] || curl -fL --retry 3 -o "$f" \
        "https://huggingface.co/rhasspy/piper-voices/resolve/main/tr/tr_TR/$v/medium/tr_TR-$v-medium.$ext"
    done
  done
fi

# ---------- 5) Başlat ----------
docker compose "${PROFILES[@]}" up -d --build

# ---------- 6) Uçtan uca test + uyanma süresi ölçümü ----------
wake() {  # modeli uyandır, hazır olana kadar geçen saniyeyi yaz (en fazla $1 sn)
  local limit="$1" t0; t0=$(date +%s)
  while [ $(( $(date +%s) - t0 )) -lt "$limit" ]; do
    curl -sk --max-time 5 -o /dev/null -X POST "https://$TTS_DOMAIN/canora/v1/warmup" -H "Authorization: Bearer $TTS_TOKEN" || true
    if curl -sk --max-time 5 "https://$TTS_DOMAIN/canora/health" | grep -q '"ready":true'; then
      echo $(( $(date +%s) - t0 )); return 0
    fi
    sleep 2
  done
  echo "-1"; return 1
}
if has canora; then
  echo
  echo "Model uyandırılıyor ve sertifika alınıyor, en fazla 4 dk bekleniyor..."
  echo "(Not: model normalde sadece video izlerken bellekte durur; 10 dk kullanılmazsa atılır.)"
  W1=$(wake 240 || true)
  if [ "$W1" != "-1" ]; then
    code=$(curl -sk --max-time 60 -o /tmp/tts_test.mp3 -w '%{http_code}' \
      -X POST "https://$TTS_DOMAIN/canora/v1/audio/speech" \
      -H "Authorization: Bearer $TTS_TOKEN" -H 'Content-Type: application/json' \
      -d '{"input":"Merhaba, Hermes ses köprüsü çalışıyor.","voice":"elif"}' || true)
    size=$(stat -c %s /tmp/tts_test.mp3 2>/dev/null || echo 0)
    if [ "$code" = "200" ] && [ "$size" -gt 2000 ]; then
      echo "SES TESTİ: BAŞARILI (Elif, $size bayt)"
    else
      echo "SES TESTİ: BAŞARISIZ (HTTP $code, $size bayt) -> 'docker compose logs canora' çıktısını Claude'a gönder"
    fi
    # Gerçekçi ölçüm: modeli uyut, tekrar uyandır (video açtığında olan budur)
    curl -sk --max-time 30 -o /dev/null -X POST "https://$TTS_DOMAIN/canora/v1/sleep" -H "Authorization: Bearer $TTS_TOKEN" || true
    sleep 2
    W2=$(wake 120 || true)
    echo "UYANMA SÜRESİ: ilk açılış ${W1} sn (sertifika dahil), video açınca uyanma ${W2} sn"
    curl -sk --max-time 30 -o /dev/null -X POST "https://$TTS_DOMAIN/canora/v1/sleep" -H "Authorization: Bearer $TTS_TOKEN" || true
    echo "Model şimdi uykuda; video izlemeye başlayınca uyanacak."
    if curl -s --max-time 10 -o /dev/null "https://$TTS_DOMAIN/canora/health"; then
      echo "SERTİFİKA: HAZIR"
    else
      echo "SERTİFİKA: henüz alınmadı (birkaç dakika sürebilir; eklenti o zamana kadar bağlanamaz)"
    fi
  else
    echo "Canora 4 dakikada hazır olmadı. 'docker compose logs canora' çıktısını Claude'a gönder."
  fi
fi

if has dikte; then
  echo
  echo "Dikte modeli uyandırılıyor (en fazla 4 dk)..."
  t0=$(date +%s); DOK=""
  while [ $(( $(date +%s) - t0 )) -lt 240 ]; do
    curl -sk --max-time 5 -o /dev/null -X POST "https://$TTS_DOMAIN/dikte/v1/warmup" -H "Authorization: Bearer $TTS_TOKEN" || true
    if curl -sk --max-time 5 "https://$TTS_DOMAIN/dikte/health" | grep -q '"ready":true'; then DOK=1; break; fi
    sleep 3
  done
  if [ -n "$DOK" ]; then
    echo "DİKTE: HAZIR (uyanma $(( $(date +%s) - t0 )) sn). Hız testi:"
    docker compose --profile dikte exec -T dikte python bench.py || echo "Hız testi çalışmadı: 'docker compose logs dikte' çıktısını Claude'a gönder"
    curl -sk --max-time 30 -o /dev/null -X POST "https://$TTS_DOMAIN/dikte/v1/sleep" -H "Authorization: Bearer $TTS_TOKEN" || true
    echo "Dikte modeli şimdi uykuda; sayfayı açınca uyanır."
  else
    echo "Dikte 4 dakikada hazır olmadı. 'docker compose logs dikte' çıktısını Claude'a gönder."
  fi
fi

echo
echo "================ EKLENTİYE GİRİLECEKLER ================"
echo "Ses kaynağı  : Hermes sunucusu"
echo "Sunucu adresi: https://$TTS_DOMAIN"
echo "API key      : $TTS_TOKEN"
echo "========================================================"
if has dikte; then
  echo "DİKTE SAYFASI: https://$TTS_DOMAIN/dikte/   (aynı API key)"
fi
