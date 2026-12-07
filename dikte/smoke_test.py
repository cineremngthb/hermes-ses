"""Derleme testi: espeak-ng ile Türkçe örnek ses üret, modelle yazıya çevir, süreyi yaz."""
import os, subprocess, sys, tempfile, time
from faster_whisper import WhisperModel

model = os.environ.get("DIKTE_MODEL", "large-v3-turbo")
with tempfile.NamedTemporaryFile(suffix=".wav") as f:
    subprocess.run(["espeak-ng", "-v", "tr", "-s", "150", "-w", f.name,
                    "Sağ böbrekte on iki milimetrelik basit kist izlendi. Safra kesesi doğal."], check=True)
    m = WhisperModel("/models/" + model, device="cpu", compute_type="int8", cpu_threads=2)
    t = time.time()
    segs, info = m.transcribe(f.name, language="tr", beam_size=5, vad_filter=True)
    text = " ".join(s.text.strip() for s in segs)
    took = time.time() - t
print(f"DİKTE TESTİ: {info.duration:.1f} sn ses {took:.1f} sn'de çevrildi -> {text!r}")
if not text.strip():
    sys.exit("DİKTE TESTİ BAŞARISIZ: boş metin")
