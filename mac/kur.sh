#!/bin/bash
# Mac mini (Apple Silicon) kurulumu: Türkçe ses + Türkçe dikte, tek servis, Mac açılınca kendiliğinden başlar.
# Kullanım (Terminal'de):  cd ~/hermes-ses && ./mac/kur.sh
# Ses motoru: varsayılan yazgı (kadın female-01, erkek male-01). Canora için:  TTS_MOTOR=canora ./mac/kur.sh
# Dikte modeli: varsayılan turbo (hızlı). Tam sürüm (daha doğru, ~2 kat yavaş):  DIKTE=tam ./mac/kur.sh
#   Seçim mac/.env'e kaydedilir; turbo'ya dönmek:  DIKTE=turbo ./mac/kur.sh
# Tekrar çalıştırmak güvenlidir (güncelleme için de aynı komut).
# Not: macOS'un bash'i eski (3.2); bu betik ona göre yazıldı.

set -e
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
MAC="$ROOT/mac"
PORT=8100
LABEL="com.hermes.ses"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/hermes-ses.log"
MOTOR="${TTS_MOTOR:-yazgi}"
YAZGI_WHL="https://huggingface.co/erkamk/yazgi-tts-1/resolve/main/dist/yazgi_tts-0.1.0-py3-none-any.whl"

dur() { echo; echo "DUR: $*"; echo "Hiçbir şey bozulmadı. Bu mesajı Claude'a gönder."; exit 1; }
adim() { echo; echo "==> $*"; }

[ "$(uname -s)" = "Darwin" ] || dur "Bu betik sadece Mac'te çalışır."
[ "$(uname -m)" = "arm64" ] || dur "Apple Silicon (M1/M2/M3/M4) Mac gerekli."

# ---------- 1) Homebrew ve sistem araçları ----------
adim "Gerekli araçlar (Homebrew, Python, espeak-ng, ffmpeg)"
if ! command -v brew >/dev/null 2>&1; then
  if [ -x /opt/homebrew/bin/brew ]; then
    eval "$(/opt/homebrew/bin/brew shellenv)"
  else
    echo "Homebrew kuruluyor. Mac giriş şifren istenecek (yazarken ekranda görünmez, normal)."
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
    eval "$(/opt/homebrew/bin/brew shellenv)"
  fi
fi
BREW="$(brew --prefix)"
# Sonraki Terminal pencerelerinde de brew bulunsun
grep -qs 'brew shellenv' "$HOME/.zprofile" || echo 'eval "$(/opt/homebrew/bin/brew shellenv)"' >> "$HOME/.zprofile"
brew install python@3.12 espeak-ng ffmpeg >/dev/null || dur "brew install başarısız oldu."
PY="$BREW/opt/python@3.12/bin/python3.12"
[ -x "$PY" ] || dur "Python 3.12 bulunamadı: $PY"

# ---------- 2) Python ortamı ----------
adim "Python paketleri (ilk seferde 5-10 dk)"
[ -d "$MAC/.venv" ] || "$PY" -m venv "$MAC/.venv"
# shellcheck disable=SC1091
. "$MAC/.venv/bin/activate"
pip install -q --upgrade pip
pip install -q torch kokoro soundfile huggingface_hub numpy fastapi uvicorn pydantic lameenc \
  mlx-whisper python-multipart || dur "pip install başarısız oldu."
if [ "$MOTOR" = "yazgi" ]; then
  pip install -q "yazgi-tts[hub] @ $YAZGI_WHL" || dur "yazgı paketi kurulamadı."
fi

# ---------- 3) Anahtar (VPS ile aynı olsun: eklentiye tek anahtar) ----------
adim "API anahtarı"
mkdir -p "$MAC/data"
if [ -f "$MAC/.env" ] && grep -q '^TTS_TOKEN=..' "$MAC/.env"; then
  echo "Mevcut anahtar kullanılıyor."
else
  echo "VPS'teki anahtarı yapıştır. VPS'te şu komut gösterir:  grep TTS_TOKEN ~/hermes-ses/.env"
  echo "(TTS_TOKEN=... satırının tamamını yapıştırabilirsin; yazarken ekranda görünmez.)"
  read -r -s -p "Anahtar: " TOK; echo
  TOK="$(printf '%s' "$TOK" | sed 's/^[[:space:]]*TTS_TOKEN=//' | tr -d '[:space:]')"
  if [ -z "$TOK" ]; then
    TOK="$(openssl rand -hex 24)"
    echo "Boş bırakıldı: Mac için YENİ bir anahtar üretildi (eklentiye ayrıca girmen gerekecek)."
  fi
  umask 077
  printf 'TTS_TOKEN=%s\n' "$TOK" > "$MAC/.env"
  chmod 600 "$MAC/.env"
fi
TOK="$(sed -n 's/^TTS_TOKEN=//p' "$MAC/.env")"

# Dikte modeli seçimi (kalıcı)
case "${DIKTE:-}" in
  tam)   DIKTE_MLX_MODEL="mlx-community/whisper-large-v3-mlx" ;;
  turbo) DIKTE_MLX_MODEL="mlx-community/whisper-large-v3-turbo" ;;
  "")    DIKTE_MLX_MODEL="$(sed -n 's/^DIKTE_MLX_MODEL=//p' "$MAC/.env")" ;;
  *)     dur "DIKTE=tam ya da DIKTE=turbo olmalı." ;;
esac
DIKTE_MLX_MODEL="${DIKTE_MLX_MODEL:-mlx-community/whisper-large-v3-turbo}"
grep -v '^DIKTE_MLX_MODEL=' "$MAC/.env" > "$MAC/.env.yeni" || true
printf 'DIKTE_MLX_MODEL=%s\n' "$DIKTE_MLX_MODEL" >> "$MAC/.env.yeni"
mv "$MAC/.env.yeni" "$MAC/.env"; chmod 600 "$MAC/.env"
export DIKTE_MLX_MODEL
echo "Dikte modeli: $DIKTE_MLX_MODEL"
echo "Anahtar: ${#TOK} karakter, ${TOK:0:4}…${TOK: -4}"

# ---------- 4) Modeller (bir kere indirilir, sonra internet gerekmez) ----------
adim "Modeller indiriliyor (ses ~350 MB, dikte turbo ~1.6 GB / tam ~3 GB)"
export HF_HOME="$MAC/hf"
if [ "$MOTOR" = "yazgi" ]; then
  python -c "from yazgi_tts import YazgiTTS; YazgiTTS(); print('yazgı modeli hazır')" || dur "yazgı modeli indirilemedi."
fi
python - <<'PYEOF' || dur "Model indirilemedi."
from huggingface_hub import hf_hub_download as d, snapshot_download as s
R = "empiriolabsai/canora-turkish"
for f in ["g2p_tr.py", "config.json", "canora-turkish.pth", "voices/elif.pt", "voices/emre.pt"]:
    d(R, f)
import os
s(os.environ["DIKTE_MLX_MODEL"])
print("modeller hazır")
PYEOF

# ---------- 5) Mac açılınca kendiliğinden başlayan servis ----------
adim "Servis kuruluyor (Mac açılınca kendiliğinden başlar)"
mkdir -p "$HOME/Library/LaunchAgents" "$(dirname "$LOG")"
ESPEAK_LIB="$BREW/lib/libespeak-ng.dylib"
umask 077
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array>
    <string>$MAC/.venv/bin/uvicorn</string><string>mac.gateway:app</string>
    <string>--host</string><string>127.0.0.1</string><string>--port</string><string>$PORT</string>
    <string>--workers</string><string>1</string>
  </array>
  <key>WorkingDirectory</key><string>$ROOT</string>
  <key>EnvironmentVariables</key><dict>
    <key>PATH</key><string>$MAC/.venv/bin:$BREW/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
    <key>TTS_TOKEN</key><string>$TOK</string>
    <key>HF_HOME</key><string>$MAC/hf</string>
    <key>HF_HUB_OFFLINE</key><string>1</string>
    <key>PHONEMIZER_ESPEAK_LIBRARY</key><string>$ESPEAK_LIB</string>
    <key>TTS_MOTOR</key><string>$MOTOR</string>
    <key>YAZGI_KADIN</key><string>${YAZGI_KADIN:-female-01}</string>
    <key>YAZGI_ERKEK</key><string>${YAZGI_ERKEK:-male-01}</string>
    <key>CANORA_THREADS</key><string>4</string>
    <key>CANORA_IDLE_MIN</key><string>30</string>
    <key>DIKTE_BACKEND</key><string>mlx</string>
    <key>DIKTE_MLX_MODEL</key><string>$DIKTE_MLX_MODEL</string>
    <key>DIKTE_IDLE_MIN</key><string>30</string>
    <key>DIKTE_DATA</key><string>$MAC/data</string>
    <key>PYTHONUNBUFFERED</key><string>1</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>$LOG</string>
  <key>StandardErrorPath</key><string>$LOG</string>
</dict></plist>
EOF
chmod 600 "$PLIST"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
# Eski servis tamamen kapanana kadar bekle (yoksa "Bootstrap failed: 5" verir)
for _ in $(seq 1 15); do
  launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || break
  sleep 1
done
BASLADI=0
for _ in 1 2 3; do
  if launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null; then BASLADI=1; break; fi
  sleep 3
done
[ "$BASLADI" = 1 ] || dur "Servis başlatılamadı."

echo -n "Servis açılıyor"
for i in $(seq 1 60); do
  if curl -s --max-time 2 "http://127.0.0.1:$PORT/health" | grep -q '"ok":true'; then echo " tamam"; break; fi
  echo -n "."; sleep 1
  [ "$i" = 60 ] && { echo; tail -30 "$LOG"; dur "Servis 60 sn'de açılmadı (yukarıdaki kayıt)."; }
done

# ---------- 6) Gerçek test ve hız ölçümü ----------
adim "Test: ses ($MOTOR) ve dikte (modeller ilk kez yüklenir)"
A="Authorization: Bearer $TOK"
curl -s -o /dev/null -X POST "http://127.0.0.1:$PORT/canora/v1/warmup" -H "$A"
curl -s -o /dev/null -X POST "http://127.0.0.1:$PORT/dikte/v1/warmup" -H "$A"
for i in $(seq 1 120); do
  c=$(curl -s "http://127.0.0.1:$PORT/canora/health"); d=$(curl -s "http://127.0.0.1:$PORT/dikte/health")
  echo "$c" | grep -q '"ready":true' && echo "$d" | grep -q '"ready":true' && break
  sleep 2
  [ "$i" = 120 ] && { tail -40 "$LOG"; dur "Modeller 4 dk'da yüklenmedi."; }
done
TXT="Toraks BT incelemesinde her iki akciğer parankiminde yer yer buzlu cam dansiteleri izlendi. Plevral efüzyon saptanmadı."
T0=$(python -c 'import time;print(time.time())')
curl -s -o /tmp/hermes_elif.mp3 -X POST "http://127.0.0.1:$PORT/canora/v1/audio/speech" -H "$A" -H "Content-Type: application/json" \
  -d "{\"model\":\"tts-1\",\"input\":\"$TXT\",\"voice\":\"elif\",\"response_format\":\"mp3\"}"
T1=$(python -c 'import time;print(time.time())')
SES=$(python -c "import subprocess;print(subprocess.run(['ffprobe','-v','error','-show_entries','format=duration','-of','csv=p=0','/tmp/hermes_elif.mp3'],capture_output=True,text=True).stdout.strip() or 0)")
python -c "s=float('$SES');t=$T1-$T0;print(f'KADIN SESİ ($MOTOR): {s:.1f} sn ses {t:.1f} sn\'de üretildi ({s/t if t else 0:.1f}x gerçek zaman)  [VPS Canora: ~1.3x]')"
[ "$(python -c "print(float('$SES')>1)")" = "True" ] || dur "Kadın sesi boş geldi (kayıt: $LOG)."
curl -s -o /tmp/hermes_emre.mp3 -X POST "http://127.0.0.1:$PORT/canora/v1/audio/speech" -H "$A" -H "Content-Type: application/json" \
  -d '{"model":"tts-1","input":"Merhaba, bu erkek sesi testidir.","voice":"emre","response_format":"mp3"}'
SES2=$(python -c "import subprocess;print(subprocess.run(['ffprobe','-v','error','-show_entries','format=duration','-of','csv=p=0','/tmp/hermes_emre.mp3'],capture_output=True,text=True).stdout.strip() or 0)")
[ "$(python -c "print(float('$SES2')>0.5)")" = "True" ] && echo "ERKEK SESİ: tamam" || dur "Erkek sesi boş geldi (kayıt: $LOG)."
afplay /tmp/hermes_elif.mp3 >/dev/null 2>&1 && afplay /tmp/hermes_emre.mp3 >/dev/null 2>&1 &

# Dikte testi: Mac'in kendi Türkçe sesi (Yelda) varsa onunla, yoksa espeak ile örnek kayıt
if say -v '?' | grep -qi '^Yelda'; then
  say -v Yelda -o /tmp/hermes_dikte.aiff "Sağ böbrekte on iki milimetrelik basit kist izlendi. Safra kesesi doğal."
else
  espeak-ng -v tr -w /tmp/hermes_dikte.aiff "Sağ böbrekte on iki milimetrelik basit kist izlendi. Safra kesesi doğal."
fi
ffmpeg -nostdin -loglevel error -y -i /tmp/hermes_dikte.aiff -ac 1 -ar 16000 /tmp/hermes_dikte.wav
R=$(curl -s -X POST "http://127.0.0.1:$PORT/dikte/v1/transcribe" -H "$A" -F "audio=@/tmp/hermes_dikte.wav")
python -c "import json,sys;j=json.loads(sys.argv[1]);a,p=j.get('audio_sec',0),j.get('proc_sec',0);print(f'DİKTE: {a:.1f} sn ses {p:.1f} sn\'de yazıya çevrildi ({a/p if p else 0:.1f}x)  [VPS tahmini: 3-8 sn/cümle]');print('Metin:',j.get('text'))" "$R" \
  || { echo "$R"; dur "Dikte testi başarısız."; }

# ---------- 7) Uyku ----------
echo
echo "Mac uykuya geçerse ses ve dikte o sırada çalışmaz (VPS yedeği devreye girer)."
read -r -p "Mac'in kendiliğinden uykuya geçmesini kapatayım mı? (ekran yine kapanır) [e/H] " ANS
if [ "$ANS" = "e" ] || [ "$ANS" = "E" ]; then
  sudo pmset -a sleep 0 disksleep 0 && echo "Uyku kapatıldı (ekran kapanması etkilenmez)."
fi

echo
echo "================ MAC KURULUMU TAMAM ================"
echo "Servis: http://127.0.0.1:$PORT  (Mac açılınca kendiliğinden başlar)"
echo "Kayıt : $LOG"
echo "Sıradaki adım: dışarıdan erişim ->  ./mac/yayinla.sh"
echo "===================================================="
