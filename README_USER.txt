OMNIFLY REV35 — RELEASE CANDIDATE

Sistem: Windows 10/11 • SketchUp 2024–2026 • XInput uyumlu kablolu gamepad.

Kurulum (son kullanıcı):
1) OmniFly_Rev36.rbz dosyasını SketchUp > Extension Manager > Install Extension ile kurun.
2) SketchUp'ı yeniden başlatın. OmniFly araç çubuğu otomatik yüklenir.
3) Gamepad takılıyken kontrolcü panelinden canlı girişleri doğrulayın.

PhotoSphere: 8192×4096 equirectangular çıktı; 12 yatay örtüşmeli açı + zenith/nadir kaynakları kullanılır.

Windows Defender uyarısı çıkarsa: yalnızca bu paketi kendiniz oluşturduysanız/sağlayıcısına güveniyorsanız “More info > Run anyway” adımını kullanın. İmzalı yayın sürümünde Authenticode önerilir.

Log: %TEMP%\OmniFly_crash.log


REV35.1 GÖRÜNTÜ DESTEĞİ
Doğrudan: JPG, JPEG, JPE, JFIF, PNG, WebP, BMP, GIF
Otomatik dönüştürme: TIFF/TIF, HEIC/HEIF, ICO, PPM, PGM
omnifly_warehouse_icon.png Extension Warehouse listeleme görselidir.


REV36 DÜZELTMELERİ
- Gamepad Bridge artık SketchUp/OmniFly yüklenirken başlamaz. Yalnız Drone modu veya Gamepad test paneli açıldığında başlar.
- Drone modu ve test paneli kapalıyken Bridge kapatılır; global gamepad arama timerları kaldırılmıştır.
- PyInstaller --onedir kullanılır; her EXE açılışında %%TEMP%% altında _MEI çıkarımı yapılmaz.
- Build sonunda _dist, _build ve release_stage otomatik silinir.
- JFIF dahil geniş görüntü formatları PanoramaWorker üzerinden PNG'ye normalize edilerek 360 görüntüleyicide açılır.
- Dönüştürülmüş viewer temp PNG'si pencere kapanınca silinir; panorama kaynak kareleri worker tamamlanınca silinir.
- omnifly_warehouse_icon.png mağaza/listing varlığıdır. SketchUp Ruby API, Extension Manager'ın yerel unsigned satırındaki gri durum simgesini özel ürün logosuyla değiştiren bir alan sağlamaz.


REV36.1
- Donanıma göre otomatik performans profili (Düşük / Orta / Yüksek). Menü: Extensions > OmniFly > Performans / Kalite.
- 360 ve fotoğraf öncesi kalite seçimi ve ağır işlem uyarısı. Gamepad fotoğrafı önerilen kaliteyi aşmaz.
- 360 çekiminde geçici olarak varsayılan ışık oranı (Light 80 / Dark 45) kullanılır, sonra eski ayar geri yüklenir.
- Kontrolcü düzeni artık %APPDATA%\OmniFly\controller_mapping.json dosyasında. İlk kurulumdan sonra bir kez yeniden kaydedin.


REV36.2 - KARARLILIK
- Aynı anda tek ağır işlem: çift tıklama ve gamepad tetiklemeleri reddedilir (durum çubuğunda yazar).
- 360 çekimi adım adım yapılır; kamera ve sahne ayrı adımlarda geri yüklenir.
- SketchUp 360 / fotoğraf sırasında kapanırsa bir sonraki açılışta kalite otomatik düşürülür.
  Sıfırlamak için: Extensions > OmniFly > Ayarlar > Güvenli Modu Sıfırla.
- GeForce 840M gibi eski / 2 GB ekran kartları otomatik olarak Düşük profile alınır.
- Bellek yetmezse panorama daha düşük çözünürlükte birleştirilir (dosya adındaki boyut değişmez).
- Pürüzsüz Önizleme düğmesine oynarken tekrar basmak oynatmayı durdurur.
- Tüm ayarlar: Extensions > OmniFly > Ayarlar.
- Çökme sürerse: Window > Preferences > Graphics altından Classic grafik motorunu deneyin.

LİSANS: LICENSE ve THIRD_PARTY_LICENSES.md dosyaları kurulum klasöründeki omnifly dizinindedir.
