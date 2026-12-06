# hermes-ses — Hermes için ses kapısı

Şu an: TR Dublaj eklentisi için doğal Türkçe seslendirme (Canora: Elif, Emre).
İleride: radyoloji raporu dikte servisi aynı HTTPS kapısı ve korumalarla buraya eklenecek.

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
- 2 veya daha az çekirdekte (örn. Hostinger KVM 2) `setup.sh` Canora'yı **otomatik olarak
  1 çekirdekle** sınırlar; diğer çekirdek her zaman Hermes ve dashboard'lara kalır.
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

## Güncelleme

```bash
cd ~/hermes-ses && git pull && docker compose --profile canora up -d --build
```

## Bakım

```bash
docker compose --profile canora up -d --build     # canora güncelle
docker compose --profile edge pull && docker compose --profile edge up -d   # edge
docker compose logs -f canora                      # sorun giderme
```
