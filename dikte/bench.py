"""Hız testi (konteyner içinde çalışır): ~20 sn'lik Türkçe rapor sesi üretir, çalışan dikte servisine gönderir.
Gerçek kullanım yolunu ölçer: model yükleme + ses çözme + yazıya çevirme. Hiçbir ayarı değiştirmez."""
import json, os, subprocess, tempfile, time, urllib.request, uuid

TEXT = ("Toraks BT incelemesinde her iki akciğer parankiminde yer yer buzlu cam dansiteleri izlendi. "
        "Sağ alt lobda on iki milimetrelik solid nodül mevcuttur. Plevral efüzyon saptanmadı. "
        "Mediastinal ve hiler lenfadenopati izlenmedi. Kalp boyutları normaldir.")
TOK = os.environ["TTS_TOKEN"]; URL = "http://127.0.0.1:8000"

def post(path, body=b"", ctype=None):
    req = urllib.request.Request(URL + path, data=body, method="POST", headers={"Authorization": "Bearer " + TOK, **({"Content-Type": ctype} if ctype else {})})
    try:
        with urllib.request.urlopen(req, timeout=600) as r: return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e: return e.code, {}

with tempfile.NamedTemporaryFile(suffix=".wav") as f:
    subprocess.run(["espeak-ng", "-v", "tr", "-s", "140", "-w", f.name, TEXT], check=True)
    audio = open(f.name, "rb").read()
b = uuid.uuid4().hex
body = (f"--{b}\r\nContent-Disposition: form-data; name=\"audio\"; filename=\"a.wav\"\r\nContent-Type: audio/wav\r\n\r\n").encode() + audio + f"\r\n--{b}--\r\n".encode()
t = time.time(); post("/v1/warmup")
while True:
    code, j = post("/v1/transcribe", body, "multipart/form-data; boundary=" + b)
    if code != 503: break
    time.sleep(2)
print(f"Model uyanma + ilk çeviri: {time.time()-t:.1f} sn")
for i in range(2):
    code, j = post("/v1/transcribe", body, "multipart/form-data; boundary=" + b)
    if code != 200: print("HATA", code, j); break
    a, p = j["audio_sec"], j["proc_sec"]
    print(f"  {a:.1f} sn ses -> {p:.1f} sn'de çevrildi ({a/p:.2f}x gerçek zaman)")
print("Metin:", j.get("text"))
print("Not: test sesi robotik (espeak); gerçek sesinle sonuç daha doğru olur. Konuşurken her cümle")
print("durduğun anda gönderildiği için beklediğin süre kabaca SON cümlenin çevrilme süresidir.")
