"""Derleme sırasında çalışır: iki sesi de gerçekten sentezler. Hata varsa imaj oluşmaz."""
import sys
import server

engine = server.make_engine()
for voice in server.VOICES:
    audio = engine.synth("Merhaba, bu bir ses testidir.", voice, 1.0)
    data, mime = server.encode(audio, "mp3")
    seconds = len(audio) / server.SAMPLE_RATE
    print(f"smoke {voice}: {seconds:.2f} sn ses, {len(data)} bayt {mime}")
    if len(data) < 2000 or seconds < 0.5:
        sys.exit(f"HATA: {voice} sesi boş/çok kısa")
print("smoke OK")
