"""Türkçe TTS — OpenAI uyumlu /v1/audio/speech sunucusu (sadece CPU).

İki motor (TTS_MOTOR ortam değişkeni):
  canora (varsayılan, VPS): empiriolabsai/canora-turkish (Apache 2.0). Sesler: elif, emre.
  yazgi  (Mac):             erkamk/yazgi-tts-1 (Apache 2.0). "elif" yuvası kadın sesine
                            (YAZGI_KADIN, varsayılan female-01), "emre" yuvası erkek sesine
                            (YAZGI_ERKEK, varsayılan male-01) bağlanır; eklenti değişmeden çalışır.
                            female-01..04 / male-01..04 adları da doğrudan kabul edilir.
Hiçbir yapay zeka API'si / LLM çağrılmaz.
"""
import asyncio
import ctypes
import gc
import hashlib
import importlib
import io
import os
import re
import shutil
import subprocess
import sys
import threading
import time
from collections import OrderedDict
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Optional

import numpy as np
from fastapi import FastAPI, Header, HTTPException
from fastapi.responses import JSONResponse, Response
from pydantic import BaseModel, Field

REPO = os.environ.get("CANORA_REPO", "empiriolabsai/canora-turkish")
MOTOR = os.environ.get("TTS_MOTOR", "canora").strip().lower()
VOICES = ("elif", "emre")
YAZGI_MAP = {"elif": os.environ.get("YAZGI_KADIN", "female-01"), "emre": os.environ.get("YAZGI_ERKEK", "male-01")}
YAZGI_NAMES = tuple(f"{g}-0{i}" for g in ("female", "male") for i in range(1, 5))
ACCEPTED = VOICES + (YAZGI_NAMES if MOTOR == "yazgi" else ())
SAMPLE_RATE = 24000
MAX_PHONEMES = 480          # model kartı: çağrı başına ~500 fonem
MAX_CHARS = 1200
THREADS = max(1, int(os.environ.get("CANORA_THREADS", "2")))
CONCURRENCY = max(1, int(os.environ.get("CANORA_CONCURRENCY", "1")))
CACHE_MAX = max(0, int(os.environ.get("CANORA_CACHE", "300")))
TOKEN = os.environ.get("TTS_TOKEN", "")
# Bellek tasarrufu: model ancak istek gelince yüklenir, bu kadar dakika istek gelmezse bellekten atılır.
IDLE_MIN = float(os.environ.get("CANORA_IDLE_MIN", "10"))   # 0 = hiç atma
EAGER = os.environ.get("CANORA_EAGER", "0") == "1"           # 1 = açılışta hemen yükle
# Kütüphaneleri (PyTorch vb.) açılışta önceden aç: model değil, sadece kod. İlk uyanma da hızlı olur.
PRELOAD_LIBS = os.environ.get("CANORA_PRELOAD_LIBS", "1") == "1"
GAP = np.zeros(int(SAMPLE_RATE * 0.08), dtype=np.float32)  # parçalar arası 80 ms


class Engine:
    """Modeli bir kez yükler; sentezi kilitle sıraya sokar (CPU'yu Hermes'in diğer işleriyle paylaşır)."""

    def __init__(self):
        import torch
        from huggingface_hub import hf_hub_download
        from kokoro import KModel

        torch.set_num_threads(THREADS)
        self.torch = torch
        sys.path.insert(0, str(Path(hf_hub_download(REPO, "g2p_tr.py")).parent))
        self.g2p = importlib.import_module("g2p_tr").TurkishG2P()
        self.model = KModel(
            repo_id=REPO,
            config=hf_hub_download(REPO, "config.json"),
            model=hf_hub_download(REPO, "canora-turkish.pth"),
        ).eval()
        self.voices = {
            v: torch.load(hf_hub_download(REPO, f"voices/{v}.pt"), weights_only=True)
            for v in VOICES
        }
        self.lock = threading.Lock()

    def phonemize(self, text: str) -> str:
        phonemes, _ = self.g2p(text)
        return phonemes or ""

    def _chunks(self, text: str):
        """Metni fonem sınırına uyan parçalara böl: önce cümle, sonra virgül, sonra kelime."""
        for sentence in re.split(r"(?<=[.!?…])\s+", text.strip()):
            if not sentence:
                continue
            ph = self.phonemize(sentence)
            if len(ph) <= MAX_PHONEMES:
                if ph:
                    yield ph
                continue
            for part in re.split(r"(?<=[,;:])\s+", sentence):
                ph = self.phonemize(part)
                if len(ph) <= MAX_PHONEMES:
                    if ph:
                        yield ph
                    continue
                words, buf = part.split(), []
                for w in words:
                    trial = " ".join(buf + [w])
                    if buf and len(self.phonemize(trial)) > MAX_PHONEMES:
                        yield self.phonemize(" ".join(buf))
                        buf = [w]
                    else:
                        buf.append(w)
                if buf:
                    yield self.phonemize(" ".join(buf))

    def synth(self, text: str, voice: str, speed: float) -> np.ndarray:
        ref = self.voices[voice]
        pieces = []
        with self.lock, self.torch.no_grad():
            for ph in self._chunks(text):
                idx = min(len(ph), ref.shape[0]) - 1
                out = self.model(ph, ref[idx], speed)
                audio = getattr(out, "audio", out)
                arr = audio.detach().cpu().numpy() if hasattr(audio, "detach") else np.asarray(audio)
                pieces.append(arr.astype(np.float32).reshape(-1))
                pieces.append(GAP)
        if not pieces:
            raise ValueError("seslendirilecek metin yok")
        return np.concatenate(pieces[:-1])


def _tempo(audio: np.ndarray, speed: float) -> np.ndarray:
    """Hızı perdeyi bozmadan değiştir (ffmpeg atempo). ffmpeg yoksa sesi olduğu gibi döndür."""
    ff = shutil.which("ffmpeg")
    if not ff or abs(speed - 1.0) < 0.01:
        return audio
    out = subprocess.run([ff, "-v", "error", "-f", "f32le", "-ar", str(SAMPLE_RATE), "-ac", "1", "-i", "pipe:0",
                          "-filter:a", f"atempo={speed:.3f}", "-f", "f32le", "pipe:1"],
                         input=audio.astype("<f4").tobytes(), capture_output=True)
    if out.returncode != 0 or not out.stdout:
        return audio
    return np.frombuffer(out.stdout, dtype="<f4").copy()


class YazgiEngine:
    """yazgı-tts-1: modeli bir kez yükler; Engine ile aynı arayüz (synth, lock)."""

    def __init__(self):
        import torch
        from yazgi_tts import YazgiTTS, RATE

        torch.set_num_threads(THREADS)
        self.rate = int(RATE)
        self.tts = YazgiTTS()
        self.lock = threading.Lock()

    def synth(self, text: str, voice: str, speed: float) -> np.ndarray:
        name = YAZGI_MAP.get(voice, voice)
        if name not in YAZGI_NAMES:
            raise ValueError(f"bilinmeyen ses: {voice}")
        if not text.strip():
            raise ValueError("seslendirilecek metin yok")
        with self.lock:
            audio = self.tts.say(text, voice=name)
        if hasattr(audio, "detach"):
            audio = audio.detach().cpu().numpy()
        arr = np.asarray(audio, dtype=np.float32).reshape(-1)
        if self.rate != SAMPLE_RATE and arr.size:
            n = int(round(arr.size * SAMPLE_RATE / self.rate))
            arr = np.interp(np.linspace(0, arr.size - 1, n), np.arange(arr.size), arr).astype(np.float32)
        if arr.size == 0:
            raise ValueError("seslendirilecek metin yok")
        return _tempo(arr, speed)


def make_engine():
    return YazgiEngine() if MOTOR == "yazgi" else Engine()


def encode(audio: np.ndarray, fmt: str) -> tuple[bytes, str]:
    pcm16 = (np.clip(audio, -1.0, 1.0) * 32767.0).astype("<i2")
    if fmt == "mp3":
        try:
            import lameenc
            enc = lameenc.Encoder()
            enc.set_bit_rate(64)
            enc.set_in_sample_rate(SAMPLE_RATE)
            enc.set_channels(1)
            enc.set_quality(2)
            return bytes(enc.encode(pcm16.tobytes()) + enc.flush()), "audio/mpeg"
        except ImportError:
            pass  # lameenc yoksa WAV'a düş
    import soundfile as sf
    buf = io.BytesIO()
    sf.write(buf, pcm16, SAMPLE_RATE, format="WAV", subtype="PCM_16")
    return buf.getvalue(), "audio/wav"


START = time.time()


def rss_mb() -> int:
    try:
        for line in open("/proc/self/status"):
            if line.startswith("VmRSS:"):
                return int(line.split()[1]) // 1024
    except Exception:
        pass
    return -1


def log(msg: str):
    # Çökme/yeniden yükleme sebebini 'docker logs' ile görebilmek için kısa olay kaydı
    print(f"[canora] {time.strftime('%H:%M:%S')} {msg} | bellek={rss_mb()} MB", flush=True)


class State:
    synths: int = 0
    engine: Optional[Engine] = None
    error: Optional[str] = None
    error_at: float = 0.0
    loading: bool = False
    last_used: float = 0.0
    cache: "OrderedDict[str, tuple[bytes, str]]" = OrderedDict()
    sem: Optional[asyncio.Semaphore] = None
    gate = threading.Lock()   # yükleme/boşaltma geçişlerini korur
    libs_ready: bool = False


def _load():
    t0 = time.time()
    log(f"model yükleniyor ({MOTOR})")
    try:
        eng = make_engine()
        # Isınma: modelin ilk çalışması tek seferlik ek süre ister (VPS'te ölçüldü).
        # Bunu uyanırken yap ki videodaki ilk cümle beklemesin.
        try:
            eng.synth("Merhaba.", VOICES[0], 1.0)
        except Exception:
            pass
        with State.gate:
            State.engine = eng
            State.error = None
            State.last_used = time.time()
        log(f"model hazır ({time.time() - t0:.1f} sn)")
    except Exception as e:  # yükleme hatası /health'te görünsün
        State.error = f"{type(e).__name__}: {e}"
        State.error_at = time.time()
        log("model YÜKLENEMEDİ: " + State.error)
    finally:
        State.loading = False


def _preimport():
    """Ağır kütüphaneleri önceden içe aktar; model ağırlıklarını yüklemez."""
    try:
        import torch  # noqa: F401
        if MOTOR == "yazgi":
            import yazgi_tts  # noqa: F401
            State.libs_ready = True
            return
        import kokoro  # noqa: F401
        from huggingface_hub import hf_hub_download
        sys.path.insert(0, str(Path(hf_hub_download(REPO, "g2p_tr.py")).parent))
        importlib.import_module("g2p_tr")
        State.libs_ready = True
    except Exception:
        pass  # olmazsa ilk uyanmada zaten içe aktarılır


def ensure_loaded() -> bool:
    """Model hazırsa True döner; değilse yüklemeyi arka planda başlatır ve False döner."""
    State.last_used = time.time()
    if State.engine is not None:
        return True
    with State.gate:
        if State.engine is None and not State.loading:
            if State.error and time.time() - State.error_at < 60:
                return False  # az önce başarısız oldu; her istekte yeniden deneme
            State.loading = True
            State.error = None
            threading.Thread(target=_load, daemon=True).start()
    return False


def _release_memory():
    gc.collect()
    try:  # serbest kalan belleği işletim sistemine geri ver
        ctypes.CDLL("libc.so.6").malloc_trim(0)
    except Exception:
        pass


def unload_if_idle(now: Optional[float] = None, force: bool = False) -> bool:
    """Uzun süre istek gelmediyse (ya da force ise) modeli bellekten atar. Süren bir sentezi bekler."""
    if IDLE_MIN <= 0 and not force:
        return False
    eng = State.engine
    now = time.time() if now is None else now
    idle = lambda: force or now - State.last_used >= IDLE_MIN * 60
    if eng is None or not idle():
        return False
    with eng.lock:
        with State.gate:
            if State.engine is not eng or not idle():
                return False
            State.engine = None
    del eng
    _release_memory()
    log("model bellekten atıldı (boşta)" if not force else "model bellekten atıldı (uyut isteği)")
    return True


def _reaper():
    while True:
        time.sleep(30)
        try:
            unload_if_idle()
        except Exception:
            pass


@asynccontextmanager
async def lifespan(app: FastAPI):
    State.sem = asyncio.Semaphore(CONCURRENCY)
    threading.Thread(target=_reaper, daemon=True).start()
    if PRELOAD_LIBS and not EAGER:
        threading.Thread(target=_preimport, daemon=True).start()
    if EAGER:
        ensure_loaded()
    yield


app = FastAPI(title="Canora Turkish TTS", docs_url=None, redoc_url=None, openapi_url=None, lifespan=lifespan)

# CORS uygulamanın içinde: hangi proxy önde olursa olsun (Traefik, Caddy, hiçbiri)
# eklentinin arka plan betiği istek atabilsin. Erişimi token korur, CORS değil.
from fastapi.middleware.cors import CORSMiddleware  # noqa: E402
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_methods=["GET", "POST", "OPTIONS"],
    allow_headers=["Authorization", "Content-Type"],
    max_age=86400,
)


class SpeechRequest(BaseModel):
    model: str = "tts-1"
    input: str = Field(..., min_length=1, max_length=MAX_CHARS)
    voice: str = "elif"
    response_format: str = "mp3"
    speed: float = Field(1.0, ge=0.5, le=2.0)


def _check_auth(authorization: Optional[str]):
    # Caddy modunda ikinci kat, Traefik modunda asıl token kontrolü.
    if TOKEN and authorization != f"Bearer {TOKEN}":
        raise HTTPException(status_code=401, detail="yetkisiz")


@app.get("/health")
async def health():
    if State.error:
        return JSONResponse({"ready": False, "loading": False, "error": State.error}, status_code=500)
    return {"ready": State.engine is not None, "loading": State.loading, "libs_ready": State.libs_ready,
            "idle_unload_min": IDLE_MIN, "voices": list(VOICES), "motor": MOTOR,
            "memory_mb": rss_mb(), "uptime_min": round((time.time() - START) / 60, 1), "synths": State.synths}


@app.post("/v1/warmup")
async def warmup(authorization: Optional[str] = Header(None)):
    """Eklenti dublaj açılınca çağırır: modeli önceden yükler, ilk cümleler beklemesin."""
    _check_auth(authorization)
    ready = ensure_loaded()
    return {"ready": ready, "loading": State.loading}


@app.post("/v1/sleep")
async def sleep_now(authorization: Optional[str] = Header(None)):
    """Modeli hemen bellekten at (ölçüm ve elle kontrol için)."""
    _check_auth(authorization)
    freed = await asyncio.to_thread(unload_if_idle, None, True)
    return {"unloaded": freed}


@app.get("/v1/audio/voices")
async def voices(authorization: Optional[str] = Header(None)):
    _check_auth(authorization)
    return {"voices": list(ACCEPTED), "motor": MOTOR}


@app.post("/v1/audio/speech")
async def speech(req: SpeechRequest, authorization: Optional[str] = Header(None)):
    _check_auth(authorization)
    voice = req.voice.lower().strip()
    if voice not in ACCEPTED:
        raise HTTPException(status_code=400, detail=f"bilinmeyen ses: {req.voice} (elif veya emre)")
    fmt = "wav" if req.response_format.lower() == "wav" else "mp3"

    text = re.sub(r"\s+", " ", req.input).strip()
    key = hashlib.sha256(f"{voice}|{req.speed:.2f}|{fmt}|{text}".encode()).hexdigest()
    hit = State.cache.get(key)
    if hit:  # önbellekten gelen ses modeli uyandırmaz
        State.cache.move_to_end(key)
        return Response(content=hit[0], media_type=hit[1])

    if not ensure_loaded():
        if State.error:
            raise HTTPException(status_code=500, detail="model yüklenemedi: " + State.error)
        raise HTTPException(status_code=503, detail="model yükleniyor")
    engine = State.engine
    if engine is None:
        raise HTTPException(status_code=503, detail="model yükleniyor")

    async with State.sem:
        try:
            audio = await asyncio.to_thread(engine.synth, text, voice, float(req.speed))
        except ValueError as e:
            raise HTTPException(status_code=400, detail=str(e))
        State.synths += 1
        # Uzun izlemede bellek parçalanıp şişmesin: arada bir boş belleği sisteme geri ver
        mem = rss_mb()
        if State.synths % 20 == 0 or mem > 1500:
            await asyncio.to_thread(_release_memory)
            if mem > 1500:
                log(f"bellek yüksekti ({mem} MB), boşaltıldı; metin {len(text)} karakter")
    data, mime = encode(audio, fmt)
    if CACHE_MAX:
        State.cache[key] = (data, mime)
        while len(State.cache) > CACHE_MAX:
            State.cache.popitem(last=False)
    return Response(content=data, media_type=mime)
