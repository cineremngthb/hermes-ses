"""Mac mini ağ geçidi: Canora (Elif/Emre) ve dikte tek süreçte, tek portta.

  /canora/...  -> canora/server.py   (VPS ile aynı API)
  /dikte/...   -> dikte/server.py    (DIKTE_BACKEND=mlx: Apple Silicon hızlı Whisper)

Sadece 127.0.0.1'i dinler; dışarıya Tailscale Funnel açar (mac/yayinla.sh).
İki model de sadece kullanılırken bellekte durur (VPS'teki gibi).
"""
import contextlib
import importlib.util
import sys
from pathlib import Path

from fastapi import FastAPI

ROOT = Path(__file__).resolve().parent.parent


def _load(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


canora = _load("canora_server", ROOT / "canora" / "server.py")
dikte = _load("dikte_server", ROOT / "dikte" / "server.py")


@contextlib.asynccontextmanager
async def lifespan(app: FastAPI):
    # Alt uygulamaların açılış işleri (boşta bellekten atma zamanlayıcıları vb.) burada çalışır
    async with canora.app.router.lifespan_context(canora.app), dikte.app.router.lifespan_context(dikte.app):
        yield


app = FastAPI(title="Hermes ses (Mac)", docs_url=None, redoc_url=None, openapi_url=None, lifespan=lifespan)
app.mount("/canora", canora.app)
app.mount("/dikte", dikte.app)


@app.get("/health")
async def health():
    return {"ok": True, "where": "mac",
            "canora_ready": canora.State.engine is not None,
            "dikte_ready": dikte.State.model is not None}
