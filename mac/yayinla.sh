#!/bin/bash
# Mac'teki ses+dikte servisini telefona ve hastane bilgisayarına aç: Tailscale Funnel (ücretsiz, HTTPS).
# Evde port açmaz, modeme dokunmaz. Kullanım:  cd ~/hermes-ses && ./mac/yayinla.sh

set -e
PORT=8100
dur() { echo; echo "DUR: $*"; exit 1; }

curl -s --max-time 2 "http://127.0.0.1:$PORT/health" | grep -q '"ok":true' || dur "Servis çalışmıyor. Önce ./mac/kur.sh"

# Homebrew yeni kurulduysa bu kabukta PATH'te olmayabilir
command -v brew >/dev/null 2>&1 || { [ -x /opt/homebrew/bin/brew ] && eval "$(/opt/homebrew/bin/brew shellenv)"; }

TS=""
if command -v tailscale >/dev/null 2>&1; then TS="tailscale"
elif [ -x /Applications/Tailscale.app/Contents/MacOS/Tailscale ]; then TS="/Applications/Tailscale.app/Contents/MacOS/Tailscale"
fi
if [ -z "$TS" ]; then
  echo "Tailscale kuruluyor (Mac şifren istenebilir)..."
  brew install --cask tailscale || dur "Tailscale kurulamadı. App Store'dan 'Tailscale' kurup bu betiği tekrar çalıştır."
  TS="/Applications/Tailscale.app/Contents/MacOS/Tailscale"
fi

if ! "$TS" status >/dev/null 2>&1; then
  open -a Tailscale || true
  echo
  echo "Tailscale uygulaması açıldı. Menü çubuğundaki Tailscale simgesinden 'Log in' de"
  echo "ve Google/GitHub hesabınla giriş yap (ücretsiz). Bitince Enter'a bas."
  read -r _
  "$TS" status >/dev/null 2>&1 || dur "Tailscale'e giriş yapılmamış görünüyor."
fi

echo
echo "Funnel açılıyor. İlk seferde Tailscale bir onay bağlantısı verebilir:"
echo "bağlantıyı aç, 'Enable' de, sonra bu betiği tekrar çalıştır."
"$TS" funnel --bg "$PORT"

HOST="$("$TS" status --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))')"
[ -n "$HOST" ] || dur "Adres alınamadı."
URL="https://$HOST"

echo -n "Dışarıdan erişim deneniyor"
for i in $(seq 1 30); do
  if curl -s --max-time 5 "$URL/health" | grep -q '"where":"mac"'; then echo " tamam"; OK=1; break; fi
  echo -n "."; sleep 2
done
[ -n "$OK" ] || echo " (sertifika ilk seferde 1-2 dk sürebilir; birazdan telefondan $URL/health aç)"

echo
echo "================ MAC ADRESİ ================"
echo "Eklenti → ⚙ Ayarlar → Ana sunucu (Mac):  $URL"
echo "Dikte sayfası (Mac):                     $URL/dikte/"
echo "Yedek sunucu (VPS) aynı kalır; Mac kapalıysa eklenti ve dikte kendiliğinden VPS'e geçer."
echo "============================================"
