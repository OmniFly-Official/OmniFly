# OmniFly

<img src="omnifly_warehouse_icon.png" alt="OmniFly logo" width="160">

SketchUp için sinematik drone / yürüyüş kamerası, gamepad kontrolü, pürüzsüz rota önizleme ve 360° PhotoSphere çekimi.

*Cinematic drone/walk camera tools, controller mapping, smooth route preview and a 360 PhotoSphere workflow for SketchUp.*

## Gereksinimler

- Windows 10/11
- SketchUp 2024–2026
- Gamepad özellikleri için XInput uyumlu kablolu gamepad

## Kurulum

1. [Releases](../../releases) sayfasından `.rbz` dosyasını indirin.
2. SketchUp’ta **Extension Manager > Install Extension** ile dosyayı seçin.
3. SketchUp’ı yeniden başlatın.

Eklenti dijital olarak imzalı değildir. Yüklenmezse Extension Manager’daki yükleme politikasını (Loading Policy) kontrol edin.

## Kullanım

- Ayarlar: **Extensions > OmniFly > Ayarlar**
- Performans profili: **Extensions > OmniFly > Performans / Kalite**
- 360° çıktı: donanım profiline göre 4096×2048, 6144×3072 veya 8192×4096

Ayrıntılar: [README_USER.txt](README_USER.txt)

## Kaynaktan derleme

1. Windows’ta 64-bit Python 3.12 kurun.
2. `BUILD_RELEASE.bat` çalıştırın. Sabit sürümlü kütüphaneleri `_venv362/` içine kendisi kurar (ilk seferde internet gerekir).
3. Paket `output/` klasörüne yazılır.

Testler (Ruby, NumPy ve Pillow gerekir), PowerShell’de:

```powershell
$env:SRC="$PWD\source"; ruby -I dev_tests/stubs dev_tests/run_tests.rb
```

## Lisans

OmniFly **açık kaynak değildir**; kaynak kodu incelenebilir. Ücretsiz kullanılabilir, izinsiz yeniden dağıtılamaz veya satılamaz. Üçüncü taraf bileşenler kendi lisanslarına tabidir. Bağlayıcı şartlar: [LICENSE](LICENSE) ([Türkçe çeviri](LICENSE.tr.md)) ve [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md).

SketchUp, Trimble Inc. şirketinin ticari markasıdır. OmniFly, Trimble ile bağlantılı değildir.
