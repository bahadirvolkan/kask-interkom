# BaSe İnterkom — ürün notları

## 2027-01-01 kullanıcı istekleri (sohbet odası)
- Sohbet odası mantığı: aynı anda konuşma (bas-konuş YOK), üst üste konuşma normal.
- Roller: host (oda sahibi), yönetici/moderatör.
- Yönetici: susturma, atma, yasaklama (ban) ve yasağı kaldırma.
- Kayıt yok. İsteğe bağlı takma ad; ad girilmezse "İsimsiz" olarak girer.
- Hedef pazar fikri: kuryeler.

## Saha notları
- Build 4: müzik + konuşma aynı anda çalıştı (iPhone hoparlörü/kulaklığı).
- Build 5 (kendi ses motoru): ses belirgin düzeldi.
- Bir denemede ses gelmedi: telefon başka cihaza (interkom) bağlı kalmıştı — uygulama hatası değil.
- Açık sorun: arada konuşma karşıya gitmiyor ("söyledim" diyor, ses gelmemiş). İncelenecek.

## Teknik yön (öneri)
- 2'den fazla kişi: P2P yerine SFU (LiveKit, açık kaynak, Hetzner'de kendi sunucumuz).
- Oda yetkileri sunucuda (token ile rol), susturma/atma LiveKit sunucu API'si.
- Kayıtsız yasak: cihaz kimliği (keychain UUID) ile; uygulama silinip kurulursa aşılabilir.
- Kendi TURN (coturn) — ücretsiz openrelay üretime uygun değil.
- Android sürümü gerekli (kuryeler ağırlıkla Android).
