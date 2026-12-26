"""Türkçe radyoloji dikte sunucusu — faster-whisper (sadece CPU), hiçbir yapay zekâ API'si çağrılmaz.

- Model sadece dikte yaparken bellekte durur; DIKTE_IDLE_MIN dakika kullanılmazsa atılır (Canora gibi).
- Ses kaydı diske yazılmaz: geçici dosyaya alınır, yazıya çevrilir, hemen silinir. Metin saklanmaz.
- Saklanan tek şey senin terim düzeltme listen (/data/duzeltmeler.json).
- Dikte sayfası da buradan sunulur: https://<alan>/dikte/
"""
import asyncio
import ctypes
import gc
import json
import os
import re
import tempfile
import threading
import time
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Optional

from fastapi import FastAPI, File, Form, Header, HTTPException, UploadFile
from fastapi.responses import FileResponse, JSONResponse
from pydantic import BaseModel, Field

# faster = VPS (CTranslate2, işlemci); mlx = Apple Silicon Mac (MLX, çok daha hızlı)
BACKEND = os.environ.get("DIKTE_BACKEND", "faster")
MLX_MODEL = os.environ.get("DIKTE_MLX_MODEL", "mlx-community/whisper-large-v3-turbo")
MODEL = os.environ.get("DIKTE_MODEL", "large-v3-turbo") if BACKEND != "mlx" else MLX_MODEL
MODEL_DIR = os.environ.get("DIKTE_MODEL_DIR", "/models")
THREADS = max(1, int(os.environ.get("DIKTE_THREADS", "2")))
BEAM = max(1, int(os.environ.get("DIKTE_BEAM", "5")))           # 5 = daha doğru, 1 = daha hızlı
IDLE_MIN = float(os.environ.get("DIKTE_IDLE_MIN", "10"))
EAGER = os.environ.get("DIKTE_EAGER", "0") == "1"
TOKEN = os.environ.get("TTS_TOKEN", "")
DATA = Path(os.environ.get("DIKTE_DATA", "/data"))
MAX_UPLOAD = 15 * 1024 * 1024   # ~15 MB (birkaç dakikalık sıkıştırılmış ses)
HERE = Path(__file__).parent

# Modele "böyle bir metin bekliyorum" ipucu: radyoloji rapor dili ve terimleri.
# Terimlerin doğru yazılmasına ciddi katkı sağlar. Düzeltme listendeki doğru terimler de eklenir.
BASE_PROMPT = (
    "Radyoloji raporu. Toraks BT: Her iki akciğer parankiminde buzlu cam dansiteleri ve konsolidasyon izlendi. "
    "Plevral efüzyon saptanmadı. Mediastinal lenfadenopati yok. Karaciğerde 12 mm hipodens lezyon, "
    "T2A hiperintens, difüzyon kısıtlaması göstermiyor. Kontrastlı MR, FLAIR, STIR, subkondral kemik iliği ödemi, "
    "sakroiliit, nodül, kist, hemanjiyom, apendisit, divertikülit, hidronefroz, kolelitiazis, safra kesesi, "
    "pankreas, dalak, böbrek, sürrenal, aort, vertebra, disk hernisi, ensefalomalazi, iskemi. "
    "Torakal ve lomber vertebralar, kompresyon fraktürü, çökme fraktürü, fraktür, osteofit, spondiloz."
)
# Whisper'ın sessizlikte uydurduğu bilinen Türkçe kalıplar
HALLUCINATIONS = re.compile(
    r"(altyazı\s*m\.?k\.?|izlediğiniz için teşekkür(ler| ederim)|abone olmayı unutmayın|"
    r"bir sonraki videoda görüşmek üzere|altyazılar? (by|tarafından)[^.!?]*)[.!?]*",
    re.IGNORECASE,
)


# ---------------- Düzeltme listesi ----------------
class Fix(BaseModel):
    wrong: str = Field(..., min_length=1, max_length=80)
    right: str = Field("", max_length=120)


class Fixes(BaseModel):
    items: list[Fix] = Field(default_factory=list, max_length=2000)


def _fix_file() -> Path:
    return DATA / "duzeltmeler.json"


def load_fixes() -> list[dict]:
    try:
        return json.loads(_fix_file().read_text("utf-8")).get("items", [])
    except Exception:
        return []


def save_fixes(items: list[dict]):
    DATA.mkdir(parents=True, exist_ok=True)
    tmp = _fix_file().with_suffix(".tmp")
    tmp.write_text(json.dumps({"items": items}, ensure_ascii=False, indent=1), "utf-8")
    tmp.replace(_fix_file())   # yarım yazılmış dosya kalmasın


def tr_lower(s: str) -> str:
    return s.replace("İ", "i").replace("I", "ı").lower()


def tr_pattern(word: str) -> str:
    # Türkçe büyük/küçük harf: İ/i ve I/ı ayrı harfler; Python'un IGNORECASE'i bunları karıştırır
    out = []
    for ch in word:
        if ch in "iİ":
            out.append("[iİ]")
        elif ch in "ıI":
            out.append("[ıI]")
        elif ch == " ":
            out.append(r"\s+")
        else:
            out.append(re.escape(ch))
    return "".join(out)


def apply_fixes(text: str, items: list[dict]) -> str:
    # Tek geçişte uygula: bir düzeltmenin sonucu başka bir düzeltmeye tekrar girmesin.
    # Uzun ifadeler önce: "sağ böbrek" kuralı "böbrek"ten önce eşleşir.
    rules = [it for it in sorted(items, key=lambda x: -len(x.get("wrong", ""))) if it.get("wrong", "").strip()]
    if not rules:
        return text.strip()
    pat = re.compile(r"(?<!\w)(?:" + "|".join(f"(?P<g{i}>{tr_pattern(r['wrong'].strip())})" for i, r in enumerate(rules)) + r")(?!\w)",
                     re.IGNORECASE)
    text = pat.sub(lambda m: rules[int(m.lastgroup[1:])].get("right", ""), text)
    return re.sub(r"[ \t]{2,}", " ", text).strip()


def build_prompt(context: str, items: list[dict]) -> str:
    terms = " ".join(dict.fromkeys(i["right"] for i in items if i.get("right")))[:300]
    # Mac (MLX) motorunda VAD yok: önceki metni isteme koyarsak sessiz/gürültülü parçada model onu
    # aynen tekrar ediyor. Orada bağlam verilmez; yalnızca rapor dili ve terimler ipucu olur.
    ctx = "" if BACKEND == "mlx" else (context or "").strip()[-200:]
    # Whisper istemi en fazla ~224 jeton; en önemli kısım (öncesindeki cümle) sona gelir
    return " ".join(x for x in (BASE_PROMPT, terms, ctx) if x)[-900:]


def clean_text(text: str) -> str:
    text = HALLUCINATIONS.sub("", text)
    return re.sub(r"\s+", " ", text).strip()


def _norm(s: str) -> str:
    s = s.replace("I", "ı").replace("İ", "i").lower()
    return re.sub(r"[^\wçğıöşü]+", " ", s).strip()


def drop_echo(text: str, context: str) -> str:
    """Model sessiz/gürültülü parçada önceki cümleyi tekrar ederse at; parça içindeki tekrarları teke indir."""
    if not text:
        return text
    sentences = [x.strip() for x in re.split(r"(?<=[.!?…])\s+", text) if x.strip()]
    kept, seen = [], set()
    tail = _norm((context or "")[-400:])
    for s in sentences:
        n = _norm(s)
        if not n or n in seen:
            continue
        if len(n) >= 8 and tail.endswith(n) or (len(n) >= 12 and n in tail[-len(n) * 3:]):
            continue
        seen.add(n)
        kept.append(s)
    return " ".join(kept)


def join_case(text: str, context: str) -> str:
    """Parça cümlenin ortasından başlıyorsa ilk harfi küçült (kısaltmalara dokunma)."""
    if not text or len(text) < 2:
        return text
    before = (context or "").rstrip()
    if not before or before[-1] in ".!?…:\n":
        return text
    first, second = text[0], text[1]
    if first.isupper() and second.islower():
        low = {"I": "ı", "İ": "i"}.get(first, first.lower())
        return low + text[1:]
    return text


# ---------------- Model yönetimi (tembel yükleme, boşta bırakma) ----------------
class State:
    model = None
    error: Optional[str] = None
    error_at: float = 0.0
    loading = False
    last_used = 0.0
    gate = threading.Lock()
    run_lock = threading.Lock()   # aynı anda tek çeviri: işlemciyi Hermes'le paylaşır
    stats = {"count": 0, "audio_sec": 0.0, "proc_sec": 0.0}


def model_path() -> str:
    p = Path(MODEL_DIR) / MODEL
    return str(p) if p.exists() else MODEL


def _load():
    try:
        if BACKEND == "mlx":
            import numpy as np
            import mlx_whisper
            # Isınma: modeli belleğe alır (mlx_whisper modeli kendi içinde önbellekte tutar)
            mlx_whisper.transcribe(np.zeros(16000, dtype=np.float32), path_or_hf_repo=MLX_MODEL, language="tr", verbose=None)
            m = {"mlx": MLX_MODEL}
        else:
            from faster_whisper import WhisperModel
            m = WhisperModel(model_path(), device="cpu", compute_type="int8", cpu_threads=THREADS, num_workers=1)
        with State.gate:
            State.model = m
            State.error = None
            State.last_used = time.time()
    except Exception as e:
        State.error = f"{type(e).__name__}: {e}"
        State.error_at = time.time()
    finally:
        State.loading = False


def ensure_loaded() -> bool:
    State.last_used = time.time()
    if State.model is not None:
        return True
    with State.gate:
        if State.model is None and not State.loading:
            if State.error and time.time() - State.error_at < 60:
                return False
            State.loading = True
            State.error = None
            threading.Thread(target=_load, daemon=True).start()
    return False


def unload_if_idle(now: Optional[float] = None, force: bool = False) -> bool:
    if IDLE_MIN <= 0 and not force:
        return False
    m = State.model
    now = time.time() if now is None else now
    idle = lambda: force or now - State.last_used >= IDLE_MIN * 60
    if m is None or not idle():
        return False
    with State.run_lock:
        with State.gate:
            if State.model is not m or not idle():
                return False
            State.model = None
    if BACKEND == "mlx":
        try:
            from mlx_whisper.transcribe import ModelHolder
            import mlx.core as mx
            ModelHolder.model = None
            ModelHolder.model_path = None
            mx.clear_cache() if hasattr(mx, "clear_cache") else mx.metal.clear_cache()
        except Exception:
            pass
    del m
    gc.collect()
    try:
        ctypes.CDLL("libc.so.6").malloc_trim(0)
    except Exception:
        pass
    return True


def _reaper():
    while True:
        time.sleep(30)
        try:
            unload_if_idle()
        except Exception:
            pass


def transcribe_file(path: str, prompt: str) -> tuple[str, float, float]:
    m = State.model
    if m is None:
        raise RuntimeError("model hazır değil")
    if BACKEND == "mlx":
        return _transcribe_mlx(path, prompt)
    with State.run_lock:
        t0 = time.time()
        segments, info = m.transcribe(
            path,
            language="tr",
            beam_size=BEAM,
            temperature=[0.0, 0.2, 0.4],
            initial_prompt=prompt,
            condition_on_previous_text=False,
            vad_filter=True,
            vad_parameters={"min_silence_duration_ms": 500},
            no_speech_threshold=0.6,
        )
        text = " ".join(s.text.strip() for s in segments)
        took = time.time() - t0
    State.last_used = time.time()
    dur = float(getattr(info, "duration", 0.0) or 0.0)
    State.stats["count"] += 1
    State.stats["audio_sec"] += dur
    State.stats["proc_sec"] += took
    return text, dur, took


def _transcribe_mlx(path: str, prompt: str) -> tuple[str, float, float]:
    import mlx_whisper
    with State.run_lock:
        t0 = time.time()
        r = mlx_whisper.transcribe(
            path, path_or_hf_repo=MLX_MODEL, language="tr", initial_prompt=prompt,
            condition_on_previous_text=False, temperature=(0.0, 0.2, 0.4),
            no_speech_threshold=0.6, verbose=None,
        )
        took = time.time() - t0
    segs = r.get("segments") or []
    # Sessiz kabul edilen parçaları at (uydurma cümleleri azaltır)
    text = " ".join(s["text"].strip() for s in segs if s.get("no_speech_prob", 0) < 0.6) if segs else r.get("text", "")
    dur = float(segs[-1]["end"]) if segs else 0.0
    State.last_used = time.time()
    State.stats["count"] += 1
    State.stats["audio_sec"] += dur
    State.stats["proc_sec"] += took
    return text, dur, took


@asynccontextmanager
async def lifespan(app: FastAPI):
    threading.Thread(target=_reaper, daemon=True).start()
    if EAGER:
        ensure_loaded()
    yield


app = FastAPI(title="Hermes dikte", docs_url=None, redoc_url=None, openapi_url=None, lifespan=lifespan)

from fastapi.middleware.cors import CORSMiddleware  # noqa: E402
# Dikte sayfası VPS'ten açılıp Mac'e de bağlanabilsin diye (anahtar yine zorunlu)
app.add_middleware(CORSMiddleware, allow_origins=["*"], allow_methods=["GET", "POST", "PUT", "OPTIONS"],
                   allow_headers=["Authorization", "Content-Type"], max_age=86400)


def _check_auth(authorization: Optional[str]):
    if TOKEN and authorization != f"Bearer {TOKEN}":
        raise HTTPException(status_code=401, detail="yetkisiz")


@app.get("/")
async def page():
    # Sayfada sır yok; anahtarı sen girersin ve sadece senin tarayıcında saklanır.
    return FileResponse(HERE / "static" / "index.html", headers={"Cache-Control": "no-cache"})


@app.get("/health")
async def health():
    if State.error:
        return JSONResponse({"ready": False, "loading": False, "error": State.error}, status_code=500)
    s = State.stats
    return {"ready": State.model is not None, "loading": State.loading, "model": MODEL, "backend": BACKEND, "beam": BEAM,
            "idle_unload_min": IDLE_MIN, "count": s["count"],
            "speed_x": round(s["audio_sec"] / s["proc_sec"], 2) if s["proc_sec"] else None}


@app.post("/v1/warmup")
async def warmup(authorization: Optional[str] = Header(None)):
    _check_auth(authorization)
    return {"ready": ensure_loaded(), "loading": State.loading}


@app.post("/v1/sleep")
async def sleep_now(authorization: Optional[str] = Header(None)):
    _check_auth(authorization)
    return {"unloaded": await asyncio.to_thread(unload_if_idle, None, True)}


@app.get("/v1/fixes")
async def get_fixes(authorization: Optional[str] = Header(None)):
    _check_auth(authorization)
    return {"items": load_fixes()}


@app.put("/v1/fixes")
async def put_fixes(body: Fixes, authorization: Optional[str] = Header(None)):
    _check_auth(authorization)
    items, seen = [], set()
    for f in body.items:
        w = re.sub(r"\s+", " ", f.wrong).strip()
        if w and tr_lower(w) not in seen:
            seen.add(tr_lower(w))
            items.append({"wrong": w, "right": re.sub(r"\s+", " ", f.right).strip()})
    await asyncio.to_thread(save_fixes, items)
    return {"items": items}


@app.post("/v1/transcribe")
async def transcribe(
    audio: UploadFile = File(...),
    context: str = Form(""),
    authorization: Optional[str] = Header(None),
):
    _check_auth(authorization)
    if not ensure_loaded():
        if State.error:
            raise HTTPException(status_code=500, detail="model yüklenemedi: " + State.error)
        raise HTTPException(status_code=503, detail="model yükleniyor")
    data = await audio.read(MAX_UPLOAD + 1)
    if len(data) > MAX_UPLOAD:
        raise HTTPException(status_code=413, detail="ses çok uzun")
    if len(data) < 200:
        return {"text": "", "raw": "", "audio_sec": 0, "proc_sec": 0}
    items = load_fixes()
    # Ses diske kalıcı yazılmaz: geçici dosya, iş bitince silinir
    with tempfile.NamedTemporaryFile(suffix=".audio", delete=True) as tmp:
        tmp.write(data)
        tmp.flush()
        try:
            raw, dur, took = await asyncio.to_thread(transcribe_file, tmp.name, build_prompt(context, items))
        except RuntimeError:
            raise HTTPException(status_code=503, detail="model yükleniyor")
        except Exception as e:
            raise HTTPException(status_code=400, detail=f"ses çözülemedi: {type(e).__name__}")
    text = join_case(drop_echo(apply_fixes(clean_text(raw), items), context), context)
    return {"text": text, "raw": raw, "audio_sec": round(dur, 2), "proc_sec": round(took, 2)}
