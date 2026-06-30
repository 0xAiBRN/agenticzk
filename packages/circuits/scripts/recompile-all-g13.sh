#!/usr/bin/env bash
# ⚠️  DEPRECATED (audit 2026-05-22 #18) — KULLANMA.
#
# G13/MS-4 — recompile all circuits affected by the 2026-05-04 constraint
# additions (r != 0 + permutation range checks).
#
# Bu script ESKİ tek-circuit ZK setini derler. ZK Shuffle Gas optimizasyonu
# (2026-05-22) shuffle'ı üç commitment-public circuit'e böldü
# (shuffle_first/mid/last_n52 + deck_commit). Bu script artık GEÇERSİZ
# verifier'lar üretir — ceremony veya production recompile için ASLA kullanma.
# Güncel ZK build pipeline'ı `packages/circuits/scripts/` altındaki
# ZK-gas recompile script(ler)inde.
#
# Order matters only for ptau reuse (pot14 -> pot16 -> pot19); each step is
# independent and any failure aborts the rest.

set -euo pipefail

# audit 2026-05-22 #18 — yanlışlıkla (özellikle ceremony sırasında) çalıştırmayı
# önle. Tarihçe/arşiv amaçlı çalıştırma gerekiyorsa ALLOW_DEPRECATED_G13=1.
if [ "${ALLOW_DEPRECATED_G13:-0}" != "1" ]; then
  echo "HATA: recompile-all-g13.sh DEPRECATED — ZK gas optimizasyonu (2026-05-22)" >&2
  echo "      sonrası geçersiz verifier üretir. Güncel ZK-gas recompile script'ini kullan." >&2
  echo "      Yine de gerekiyorsa: ALLOW_DEPRECATED_G13=1 bash $0" >&2
  exit 1
fi

export PATH="$HOME/.foundry/bin:$HOME/.local/share/pnpm:$HOME/.local/bin:$PATH"

CIRCUITS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$CIRCUITS_DIR"

mark() {
  echo ""
  echo "================================================================"
  echo "[$(date +%H:%M:%S)] $*"
  echo "================================================================"
}

mark "1/3 shuffle_permutation (pot14, N=52)"
bash scripts/compile-shuffle.sh

mark "2/3 shuffle_encrypt N=4 (pot16) → ShuffleEncryptVerifier"
CIRCUIT=shuffle_encrypt VERIFIER_NAME=ShuffleEncryptVerifier N=4 POT=16 \
  bash scripts/compile-shuffle-encrypt.sh

mark "3/3 shuffle_encrypt_n52 (pot19) → ShuffleEncrypt52Verifier"
CIRCUIT=shuffle_encrypt_n52 VERIFIER_NAME=ShuffleEncrypt52Verifier N=52 POT=19 \
  bash scripts/compile-shuffle-encrypt.sh

mark "post: SSTORE2 IC pointer refactor for ShuffleEncrypt52Verifier"
# snarkjs raw export → 26 KB IC consts → EIP-170 ihlali. SSTORE2 ile
# IC[0..418] dış-kontrat blob'una taşınır, runtime <24 KB altına iner.
cp ../contracts/src/verifiers/ShuffleEncrypt52Verifier.sol \
   ../contracts/src/verifiers/ShuffleEncrypt52Verifier.snarkjs.sol.bak
node ../contracts/scripts/gen-ic-pointer.mjs

mark "post: snarkjs Solidity-literal calldata → JSON (foundry vm.parseJson uyumlu)"
# Test'ler hardcoded sabit yerine JSON okur — her zkey değişiminde manuel
# güncelleme yerine recompile sonrası bu adım yenisini üretir.
node scripts/calldata-txt-to-json.mjs build/shuffle_calldata.txt              build/shuffle_calldata.json
node scripts/calldata-txt-to-json.mjs build/shuffle_encrypt_calldata.txt      build/shuffle_encrypt_calldata.json
node scripts/calldata-txt-to-json.mjs build/shuffle_encrypt_n52_calldata.txt  build/shuffle_encrypt_n52_calldata.json

mark "DONE — verifiers refreshed"
ls -la ../contracts/src/verifiers/
