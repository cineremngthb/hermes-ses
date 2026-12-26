# hermes-ses — Hermes için ses kapısı

- **canora**: TR Dublaj eklentisi için doğal Türkçe seslendirme (Elif, Emre)
- **dikte**: Türkçe radyoloji raporu dikte (faster-whisper large-v3-turbo), telefondan ve bilgisayardan tarayıcıyla

İkisi de aynı HTTPS kapısını, aynı anahtarı ve aynı korumaları kullanır; ikisi de sadece kullanılırken bellekte durur.

## Ne yapar

Doğal sesleri telefon üretemiyor (WebSocket engeli, ağır modeller). Bu köprü sesi
**Hermes VPS'inde** üretip telefona düz HTTPS ile MP3 gönderir.

## Token / maliyet

**Hiçbir yapay zeka API'si çağrılmaz, LLM token'ı harcanmaz.**
- Canora ve Piper modelleri tamamen senin VPS'inde, işlemcide çalışır
- Edge, Microsoft'un ücretsiz okuma servisidir
- Panelde girdiğin "API key" sadece bu köprünün şifresidir; bir tüketim kotası değildir
- Tek maliyet: video izlerken VPS işlemcisinin birkaç saniyelik kullanımı

## Sesler

| Profil | Kadın | Erkek | Not |
|---|---|---|---|
| **canora** (önerilen) | Elif | Emre | Yerel, doğal, Apache 2.0 |
| edge | Emel, Ava, Emma | Ahmet, Andrew, Brian | Microsoft; VPS IP'si engellenebilir |
| piper | — | Fahrettin | Hafif yedek, daha robotik |

Canora (empiriolabsai/canora-turkish) model kartındaki ölçümler: Elif UTMOS 4.24,
Emre 4.04 (1–5, yüksek = doğal); karşılaştırma için Piper DFKI 3.60.

## Traefik varsa (Hostinger Docker şablonları)

`setup.sh` sunucuda Traefik'i kendisi bulur ve Canora'yı ona etiketlerle bağlar — tıpkı
Hermes'in yayınlandığı gibi. Caddy kurulmaz, 80/443'e dokunulmaz, Traefik'in ayarları
değişmez. Sertifikayı mevcut `letsencrypt` çözücüsü alır.

Bu modda token kontrolünü Canora uygulaması kendisi yapar; Traefik ayrıca istek hızını
sınırlar. `/canora/health` dışındaki her istek token ister.

## Kurulum

VPS'te (Hermes konteynerinin içinde DEĞİL, sunucunun kendisinde: `root@srv...`):

```bash
cd ~ && git clone https://github.com/cineremngthb/hermes-ses.git
cd ~/hermes-ses
./check-vps.sh        # VPS taşır mı? (hiçbir şey kurmaz)
./setup.sh canora
```

İlk derleme 5–15 dk sürer: model indirilir ve **derleme sırasında iki ses de gerçekten
sentezlenip test edilir** — bir sorun varsa imaj hiç oluşmaz, çalışırken sürpriz çıkmaz.

Sonunda adres ve token yazdırılır. Eklenti panelinde:
**Ses kaynağı → Hermes sunucusu**, adres + token'ı yapıştır, ses olarak Elif veya Emre,
**Sesi test et**.

Microsoft seslerini de istersen önce test et, çalışıyorsa ekle:
```bash
./test-edge.sh
./setup.sh canora edge
```

## Kaynak kullanımı — dashboard'larını yavaşlatır mı?

**Önce ölç:** `./check-vps.sh` — hiçbir şey kurmaz, çekirdek/bellek/disk durumuna bakıp
Canora'nın uygun olup olmadığını söyler.

- **Video izlemiyorken:** model bellekte **durmaz**. Canora açılışta modeli yüklemez; eklentide
  Hermes modunda dublajı açınca uyandırılır, **10 dakika** istek gelmezse bellekten atılır.
  Uykudayken konteyner sadece Python ve kütüphaneleri tutar (model yüklüyken ~1.5 GB'a karşı
  birkaç yüz MB, tahmini). Süreyi değiştirmek: `.env`'ye `CANORA_IDLE_MIN=5` (0 = hiç atma).
- **Uyanma:** kütüphaneler açılışta önceden açılır, uyanmada sadece model dosyası okunur.
  `setup.sh` uyanma süresini kurulumda ölçüp yazar. Yüklenirken eklenti cihaz sesiyle konuşur.
  Eklenti dublajı açınca ve videoyu başlatınca sunucuyu uyandırır.
- **Elle kontrol:** `/canora/v1/sleep` (token ile) modeli hemen bellekten atar.
- **İzlerken:** her cümle için birkaç saniyelik işlemci yükü (en fazla 2 çekirdek).
- **Öncelik düşük:** `cpu_shares: 256` — işlemci için yarışma olursa dashboard'lar ve Hermes
  önce gelir, Canora sadece boşta kalan işlemciyi kullanır.
- **Bellek biterse önce Canora kapanır** (`oom_score_adj: 900`), Hermes'e dokunulmaz.
- Aynı cümle tekrar istenirse önbellekten gelir (ileri-geri sarmada işlemci harcamaz).
- Canora en fazla 2 çekirdek kullanır ama önceliği düşük; KVM 2'de 1 çekirdek sınırı sesi
  gerçek zamanın altına düşürdüğü için kaldırıldı. Hız ölçümü: `./hiz-testi.sh`
- Bellek darsa sadece izlerken çalıştır:
  `docker compose stop canora` / `docker compose start canora`
- İlk derleme (5–15 dk) ağır bir iş; Hermes'in zamanlanmış taramalarının olmadığı bir
  saatte çalıştır.

## Güvenlik

- canora/edge/piper portları **dışarıya kapalı**; tek giriş proxy (Traefik ya da Caddy)
- Caddy modunda yanlış token servislere hiç ulaşmaz; her iki modda Canora kendi içinde de
  token kontrol eder
- Canora konteyneri root olmayan kullanıcıyla çalışır, çalışırken internete çıkmaz
  (`HF_HUB_OFFLINE=1`, model imajın içinde)
- `/docs` gibi API dokümantasyon sayfaları kapalı, `Server` başlığı gizli
- Token rastgele 48 karakter, `.env` `chmod 600`
- Not: model deposundaki `g2p_tr.py` (Türkçe fonemleyici) derleme sırasında indirilip
  çalıştırılır. İstersen derlemeden önce
  huggingface.co/empiriolabsai/canora-turkish üzerinden içeriğini incele.

## Mevcut proxy varsa (80/443 doluysa)

Dashboard'ların için zaten nginx/Traefik/Caddy çalışıyorsa `setup.sh` durur. O zaman
`docker-compose.yml`'den caddy servisini sil, canora'ya `"127.0.0.1:8001:8000"` port
ver ve mevcut proxy'ne ekle: `/canora/*` → `127.0.0.1:8001` (önek silinerek), Bearer
token kontrolü, CORS başlıkları (`Access-Control-Allow-Origin: *`,
`Allow-Headers: Authorization, Content-Type`, OPTIONS için 204).

## Dikte (Türkçe radyoloji)

```bash
cd ~/hermes-ses && git pull && ./setup.sh dikte
```

İlk derleme 10–25 dk: konuşma tanıma modeli (~1.6 GB) indirilir ve **derleme sırasında Türkçe
örnek bir sesle gerçekten test edilir**. Sonunda sunucunun gerçek hızı ölçülüp yazılır.

Sayfa: `https://<adres>/dikte/` — telefonda ve bilgisayarda tarayıcıdan açılır, kurulum yok.
Anahtar: TR Dublaj'a girdiğin anahtarın aynısı (sadece o tarayıcıda saklanır).

- Metinde yazının gelmesini istediğin yere dokun → 🎙️ (bilgisayarda **F9**) → konuş.
  Her durduğunda o cümle sunucuya gider; sen konuşmaya devam ederken önceki cümle yazıya
  çevrilir. Yazı imlecin olduğu yere eklenir; dikte sürerken başka yere dokunursan oraya geçer.
- **Terim düzeltmeleri:** yanlış yazılan kelimeyi seç → "Seçili kelimeyi düzelt" → doğrusunu yaz.
  Hem o an metinde düzeltilir hem bundan sonra otomatik düzeltilir; doğru terim ayrıca modele
  ipucu olarak verilir, böylece model onu daha iyi tanır. Liste sunucuda tutulur, tüm
  cihazlarında ortak. Türkçe İ/ı ayrımına duyarlı, "sağ böbrek" gibi çok kelimeli de olur.
- Model: `large-v3-turbo`, int8, beam 5 (doğruluk öncelikli). Hız ölçümü: `./dikte-hiz-testi.sh`
- Daha hızlı istersen `.env`'ye `DIKTE_BEAM=1` (biraz daha az doğru) ekleyip
  `docker compose --profile dikte up -d` yap.

**Gizlilik:** ses kaydı diske yazılmaz (geçici dosya, çeviri bitince silinir), metin hiçbir
yerde saklanmaz, hiçbir dış servise gitmez. Saklanan tek şey düzeltme listesi. Yine de
hasta adı, TC, protokol numarası gibi kimlik bilgisi söyleme; hastanede kullanmadan önce
kurumunun kurallarına bak.

**Kaynak:** model sadece dikte yaparken bellekte (~1.5–2 GB), 10 dk kullanılmazsa atılır.
Canora ile aynı korumalar: düşük işlemci önceliği (`cpu_shares: 256`), bellek biterse önce
dikte kapanır (`oom_score_adj: 900`), Hermes'e dokunulmaz.

## Mac mini (Apple Silicon) — hızlı ses ve dikte

VPS'in 2 çekirdeği Elif'i ancak gerçek zamanın ~1.3 katı hızda üretiyor; Mac mini çok daha hızlı.
Mac'te tek servis çalışır (`mac/gateway.py`): `/canora` (ses) ve `/dikte` (MLX Whisper).

**Ses motoru Mac'te yazgı** (erkamk/yazgi-tts-1, Apache 2.0): Canora'dan daha doğal. Eklenti değişmez:
eklentide **Elif** seçince yazgı kadın sesi (`female-01`), **Emre** seçince yazgı erkek sesi (`male-01`)
çalışır. Başka bir yazgı sesi seçmek için: `YAZGI_KADIN=female-02 ./mac/kur.sh` (erkek için `YAZGI_ERKEK`). VPS'te motor Canora kalır; Mac kapalıysa eklenti
VPS'e geçer ve Canora'nın Elif/Emre sesleri çalışır. Mac'te Canora'ya dönmek: `TTS_MOTOR=canora ./mac/kur.sh`.
VPS'e hiçbir yük eklenmez: eklenti ve dikte sayfası **önce Mac'i dener, Mac kapalıysa VPS'e geçer**.

```bash
# Mac'te Terminal:
git clone https://github.com/cineremngthb/hermes-ses ~/hermes-ses
cd ~/hermes-ses && ./mac/kur.sh       # araçlar, modeller, otomatik başlatma, hız testi
./mac/yayinla.sh                      # Tailscale Funnel: https://<mac>.ts.net adresi
```

- Anahtar: kur.sh VPS'teki anahtarı sorar (aynı anahtar = eklentide tek anahtar).
- Eklenti → ⚙ Ayarlar → **Mac adresi**; dikte sayfası → Ayarlar → **Mac adresi**.
- Servis Mac açılınca kendiliğinden başlar (launchd), kayıt: `~/Library/Logs/hermes-ses.log`.
- Güncelleme: `cd ~/hermes-ses && git pull && ./mac/kur.sh`
- Modeller sadece kullanılırken bellekte (30 dk boşta kalınca atılır).
- Dikte modeli: varsayılan `large-v3-turbo` (hızlı). Daha doğru tam sürüm (~3 GB, ~2 kat yavaş):
  `DIKTE=tam ./mac/kur.sh` — seçim kaydedilir; geri dönmek: `DIKTE=turbo ./mac/kur.sh`

## Güncelleme

```bash
cd ~/hermes-ses && git pull && docker compose --profile canora up -d --build
cd ~/hermes-ses && git pull && docker compose --profile dikte up -d --build   # dikte
```

## Bakım

```bash
docker compose --profile canora up -d --build     # canora güncelle
docker compose --profile edge pull && docker compose --profile edge up -d   # edge
docker compose logs -f canora                      # sorun giderme
```
