# Çok-katılımcılı Trusted Setup Ceremony — Plan & Katılım Rehberi

> English version: [`CEREMONY_OUTREACH.md`](CEREMONY_OUTREACH.md)

AgenticZK'nın mental-poker ZK devreleri (Groth16) bir **trusted setup** gerektirir. Faz 1
(MVT) tek-katılımcılı snarkjs ceremony kullandı — testnet için kabul edilebilir ama
**mainnet'e bilinçli olarak uygun değil**. Mainnet'ten önce devreler **çok-katılımcılı**
bir ceremony ile yeniden anahtarlanmalı; böylece güven varsayımı "tek deployer dürüsttü"
yerine "N katılımcıdan en az biri dürüsttü" olur. Demo / lisans kapsamı için bkz.
[`../DISCLAIMER.md`](../DISCLAIMER.md).

## Neden çok-katılımcılı

Çok-katılımcılı ceremony'de N katılımcı sırayla rastgelelik katar. Güvence şudur:
**N katılımcının N−1'i kötü niyetli olsa bile setup sağlam kalır** — yalnızca bir dürüst
katkı yeterli. Tek-katılımcılı ceremony ise yalnızca o tek katılımcı kadar güvenilirdir:
"toxic waste" (gizli rastgelelik) ele geçirilirse mental-poker bütünlüğü çöker (sahte
karıştırma / sızdırılmış hole kartlar).

**Hedef:** ≥10 bağımsız katılımcı. Referans: Tornado Cash 1114, Aztec 176, Zcash 6 ile
başladı — ~10 minimum yeterli güven artışı sağlar. ~5'in altı yetersizdir. Zaman baskısı
yok (HC#7); tipik bir ceremony 1–4 hafta açık kalır.

**Katkı gereken devreler:**
- `shuffle_encrypt_n52.circom` — Barnett-Smart re-encryption shuffle (N=52)
- `elgamal_decrypt.circom` — Chaum-Pedersen DLEQ kısmi şifre çözme
- `shuffle_permutation.circom` — yardımcı permütasyon ispatı

## Katılım rehberi

### Ön-koşullar

- node 20+, snarkjs ≥ 0.7
- önceki katılımcının `.zkey` dosyasını indirmenin bir yolu
- ~50 MB disk (her `.zkey` ~13 MB × 3 devre + ara dosyalar)
- ~10 dakika

### Adım adım

**1. snarkjs kur (yoksa):**

```bash
npm install -g snarkjs
```

**2. Sıranı bekle** — ceremony koordinatörü katılımcı sırasını duyurur. Sıran gelince
**`prev_circuit.zkey`** dosyasını (önceki katılımcının çıktısı) alırsın.

**3. Katkı ver (her devre için ayrı):**

```bash
# Örnek: shuffle_encrypt_n52
snarkjs zkey contribute \
  shuffle_encrypt_n52_prev.zkey \
  shuffle_encrypt_n52_my_contribution.zkey \
  --name="<benzersiz katılımcı adı>" \
  -e="<rastgele entropi — klavyeden ~32 rastgele karakter>"
```

Komut entropini OS RNG ile karıştırır. Katkıdan sonra entropini **sil / unut** — bu
"toxic waste"tir; "bir dürüst katılımcı yeter" güvencesi en az bir katkıcı bunu yaptıkça
geçerlidir.

**4. Çıktıyı paylaş:**

```bash
sha256sum shuffle_encrypt_n52_my_contribution.zkey
# Hash + .zkey dosyasını koordinatöre gönder
```

**5. Doğrula (kendi başına):**

```bash
snarkjs zkey verify_from_init \
  pot19_final.ptau \
  shuffle_encrypt_n52_initial.zkey \
  shuffle_encrypt_n52_my_contribution.zkey
# Beklenen: "[INFO] snarkJS: ZKey OK"
```

### Ceremony tamamlandıktan sonra

Koordinatör final `.zkey` dosyalarını + tüm katkı-hash zincirini (ve sha256'sını) yayınlar;
böylece **herkes** zinciri yeniden üretip denetleyebilir:

```bash
snarkjs zkey verify_from_init \
  pot19_final.ptau \
  shuffle_encrypt_n52_initial.zkey \
  shuffle_encrypt_n52_FINAL.zkey
```

İmzalı transcript ile doğrulanmış çok-katılımcılı `.zkey` seti, bir mainnet sürümünü
bağlayan şeydir (bkz. [`../SECURITY.md`](../SECURITY.md) ve `DEPLOYMENT.md`);
solo/tek-katılımcılı zkey deploy anında bilinçli olarak reddedilir.
