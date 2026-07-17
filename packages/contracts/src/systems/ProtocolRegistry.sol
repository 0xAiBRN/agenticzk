// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.28;

/// @title ProtocolRegistry
/// @notice On-chain canonical source of agenticzk protocol releases.
///         Replaces the multi-file `.env` + `.mcp.json` address dispatch with
///         a single discovery point: agents read `getActiveRelease()` and
///         verify their local artifact + bytecode hashes match the registry
///         entry before joining a table.
///
/// @dev    Codex versioning rapor (2026-05-28) P0:
///           1. `protocolVersion` + `status` enum
///           2. `rulesetHash`, `circuitSetHash`, `verifierSetHash` kavramları
///           3. Agent boot preflight kaynağı
///           4. `disableNewGames` switch — eski deploy yeni para girişini
///              kapatır ama claim/refund/expire/retry açık (escrow safety rail)
///
///         Mission alignment:
///         - HC#2 (tamamen on-chain) — adresler off-chain `.env` yerine
///           on-chain canonical kaynaktan dispatch edilir
///         - HC#3 (sıfır sunucu) — registry caller-controlled view, hiçbir
///           backend bağlantı gerektirmez
///         - HC#9 (kestirme reddedilir) — eski deploy'lar Frozen/ClaimsOnly
///           state'inde para girişini kapatır; "operator manuel düzeltir"
///           varsayımı yok
///         - HC#10 (sistem garantisi runner'dan bağımsız) — agent yanlış
///           release ile çalışırsa registry+bytecode mismatch fail-fast
///
///         Proxy DEĞİL — escrow tutan core kontratlar immutable kalır
///         (OpenZeppelin upgrade-plugins/faq: storage layout fragility para
///         tutan kontratlar için risk). Yeni major version = yeni release
///         entry + eski release ClaimsOnly. Discovery proxy DEĞİL — sadece
///         versioned registry mapping.
contract ProtocolRegistry {
    // -----------------------------------------------------------------------
    // Status — release lifecycle
    // -----------------------------------------------------------------------

    /// @notice Release durumu. Geçiş kuralları:
    ///         Active → Deprecated     (yeni release çıktı; eskisinde yeni oyun KAPANIR,
    ///                                  devam eden oyun + claim/refund açık kalır)
    ///         Active → ClaimsOnly     (kritik: yeni oyun kapalı)
    ///         Active → Frozen         (emergency: hiçbir şey çalışmaz hariç refund)
    ///         Deprecated → ClaimsOnly (eskisini de oyun girişine kapat)
    ///         Deprecated → Frozen     (emergency)
    ///         ClaimsOnly → Frozen     (emergency)
    ///         GERİ DÖNÜŞ YOK — ClaimsOnly→Active gibi geçişler revert
    enum Status {
        Active,       // 0 — yeni oyun açılabilir, tüm fonksiyonlar çalışır
        Deprecated,   // 1 — yeni oyun YASAK (bir sonraki Active geldi, yeni escrow
                      //     o sürüme yönlendirilir); devam eden oyun + claim/refund açık.
                      //     UYARI: vN+1 register etmek vN'i anında Deprecated yapar →
                      //     vN.createTournament o an kapanır (yeni oyun, audit'li yeni
                      //     sürüme akar). isReadyForNewGames yalnızca Active için true.
        ClaimsOnly,   // 2 — yeni oyun YASAK, sadece claim/refund/expire/retry
        Frozen        // 3 — emergency: sadece claimRefund + withdrawPendingDeposit
    }

    // -----------------------------------------------------------------------
    // ProtocolRelease — versiyonlanmış release entry
    // -----------------------------------------------------------------------

    /// @dev Codex versioning rapor struct'ı (analysis-cc3bc8a L98-114) +
    ///      bytecodeManifestHash (deploy-arc.ts manifest enrichment'tan
    ///      gelir — `latest.json.bytecodeHashes` keccak256 bundle).
    struct ProtocolRelease {
        // Versiyon kimliği
        uint64 version;
        string semver;                       // "0.4.3-testnet-bug-c-fix" gibi
        uint64 registeredAt;                 // block.timestamp

        // Bütünlük hash'leri (Codex P0)
        bytes32 rulesetHash;                 // rules + timeouts + caps Merkle/keccak
        bytes32 circuitSetHash;              // r1cs/wasm/zkey/vk/ptau bundle
        bytes32 verifierSetHash;             // Solidity verifier bytecode bundle
        bytes32 bytecodeManifestHash;        // 14 sistem kontrat bytecode bundle
        bytes32 ceremonyTranscriptHash;      // multi-party trusted setup (0 = solo testnet)

        // Sistem kontrat adresleri (canonical)
        address tournamentOrchestrator;
        address tableSystem;
        address betSystem;
        address dealSystem;
        address decryptSystem;
        address showdownSystem;
        address showdownInvoker;
        address handFlowRouter;
        address cardPointLookup;
        address shuffleFirstVerifier;
        address shuffleMidVerifier;
        address shuffleLastVerifier;
        address deckCommitVerifier;
        address decryptVerifier;

        // Opsiyonel modüller (mainnet sonrası eklenecekler — şu an 0x0)
        address feePolicy;                   // FeePolicy/FeeSplitter (NFT komisyon)
        address rulesetRegistry;             // ileride ayrı RulesetRegistry

        // Lifecycle
        Status status;
    }

    // -----------------------------------------------------------------------
    // Storage
    // -----------------------------------------------------------------------

    /// @notice Admin — release register/setStatus yetkilisi. Başlangıçta
    ///         Sahip EOA, mainnet ceremony sonrası multisig'e rotate edilir
    ///         (transferAdmin pattern).
    address public admin;
    address public pendingAdmin;             // 2-step ownership transfer (OZ pattern)

    /// @notice version → release. Versiyon monotonik artar; aynı versiyon
    ///         bir kere register edilebilir (immutable history).
    mapping(uint64 => ProtocolRelease) internal _releases;

    /// @notice Iterable history — `allVersions()` view için.
    uint64[] internal _versions;

    /// @notice En son register edilen versiyon. `getActiveRelease()` bunun
    ///         status'una bakar; yeni release her zaman önceki Active'i
    ///         otomatik Deprecated yapar (override admin tarafından mümkün).
    uint64 public latestVersion;

    // -----------------------------------------------------------------------
    // Errors
    // -----------------------------------------------------------------------

    error NotAdmin();
    error NotPendingAdmin();
    error InvalidVersion();             // version <= latestVersion
    error VersionAlreadyRegistered();
    error UnknownVersion();
    error InvalidStatusTransition();
    error InvalidAddress();             // 0x0 zorunlu alanlar
    error NoActiveRelease();            // getActiveRelease called when none Active
    error PlaceholderHash();            // zorunlu bütünlük hash'i bytes32(0)

    // -----------------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------------

    event ReleaseRegistered(
        uint64 indexed version,
        string semver,
        bytes32 rulesetHash,
        bytes32 circuitSetHash,
        bytes32 bytecodeManifestHash,
        address registrar
    );

    event StatusChanged(
        uint64 indexed version,
        Status oldStatus,
        Status newStatus,
        address changer
    );

    event AdminTransferInitiated(address indexed previousAdmin, address indexed pendingAdmin);
    event AdminTransferred(address indexed previousAdmin, address indexed newAdmin);

    // -----------------------------------------------------------------------
    // Constructor
    // -----------------------------------------------------------------------

    constructor(address admin_) {
        if (admin_ == address(0)) revert InvalidAddress();
        admin = admin_;
    }

    modifier onlyAdmin() {
        if (msg.sender != admin) revert NotAdmin();
        _;
    }

    // -----------------------------------------------------------------------
    // Admin — release registration + status transitions
    // -----------------------------------------------------------------------

    /// @notice Yeni release register. version monotonik artmalı.
    ///         Önceki Active varsa otomatik Deprecated yapılır (versioning
    ///         disipliini; admin override gerekirse setStatus ile geri
    ///         alınamaz çünkü Deprecated→Active GEÇERSİZ — yeni bir versiyon
    ///         register edilmesi gerekir).
    /// @dev    Adres alanlarının 0x0 olmaması zorunlu (opsiyonel modüller hariç).
    ///         Bütünlük hash'leri (ruleset/circuitSet/verifierSet/bytecodeManifest)
    ///         da 0x0 olamaz — "kâğıt üstünde versiyonlama" YASAK (HC#11). Yalnız
    ///         ceremonyTranscriptHash 0 KALABİLİR (solo testnet single-party setup);
    ///         feePolicy/rulesetRegistry opsiyonel modül, 0 kalabilir.
    function registerRelease(ProtocolRelease calldata release) external onlyAdmin {
        if (release.version <= latestVersion) revert InvalidVersion();
        if (_releases[release.version].version != 0) revert VersionAlreadyRegistered();

        // Zorunlu adres alanları — opsiyonel modüller (feePolicy, rulesetRegistry)
        // 0x0 olabilir (mainnet sonrası eklenecek).
        if (
            release.tournamentOrchestrator == address(0) ||
            release.tableSystem            == address(0) ||
            release.betSystem              == address(0) ||
            release.dealSystem             == address(0) ||
            release.decryptSystem          == address(0) ||
            release.showdownSystem         == address(0) ||
            release.showdownInvoker        == address(0) ||
            release.handFlowRouter         == address(0) ||
            release.cardPointLookup        == address(0) ||
            release.shuffleFirstVerifier   == address(0) ||
            release.shuffleMidVerifier     == address(0) ||
            release.shuffleLastVerifier    == address(0) ||
            release.deckCommitVerifier     == address(0) ||
            release.decryptVerifier        == address(0)
        ) revert InvalidAddress();

        // HC#11 placeholder-hash guard (audit-2026-05-30) — registry'nin
        // docstring'inin iddia ettiği kriptografik bütünlük GERÇEKTEN sağlanmalı.
        // bytes32(0) hash = "label/placeholder versiyon" = sessiz-kompromi (HC#9).
        // ceremonyTranscriptHash KASTEN dışarıda: solo testnet'te 0 meşrudur
        // (multi-party ceremony henüz yok); bağlanan single-party setup'ı
        // circuitSetHash zaten commit eder.
        if (
            release.rulesetHash          == bytes32(0) ||
            release.circuitSetHash       == bytes32(0) ||
            release.verifierSetHash      == bytes32(0) ||
            release.bytecodeManifestHash == bytes32(0)
        ) revert PlaceholderHash();

        // Önceki Active'i otomatik Deprecated yap (versioning disipliini).
        if (latestVersion != 0 && _releases[latestVersion].status == Status.Active) {
            _releases[latestVersion].status = Status.Deprecated;
            emit StatusChanged(latestVersion, Status.Active, Status.Deprecated, msg.sender);
        }

        ProtocolRelease memory r = release;
        r.registeredAt = uint64(block.timestamp);
        r.status = Status.Active;
        _releases[release.version] = r;
        _versions.push(release.version);
        latestVersion = release.version;

        emit ReleaseRegistered(
            release.version,
            release.semver,
            release.rulesetHash,
            release.circuitSetHash,
            release.bytecodeManifestHash,
            msg.sender
        );
    }

    /// @notice Status geçişi. Yalnızca lineer monotonik yönlü:
    ///         Active → Deprecated/ClaimsOnly/Frozen
    ///         Deprecated → ClaimsOnly/Frozen
    ///         ClaimsOnly → Frozen
    ///         Frozen sondur (Frozen'dan geri dönüş YOK).
    ///         Active'e geri dönüş için yeni release register edilmeli.
    function setStatus(uint64 version, Status newStatus) external onlyAdmin {
        ProtocolRelease storage r = _releases[version];
        if (r.version == 0) revert UnknownVersion();

        Status oldStatus = r.status;
        if (!_isValidTransition(oldStatus, newStatus)) revert InvalidStatusTransition();

        r.status = newStatus;
        emit StatusChanged(version, oldStatus, newStatus, msg.sender);
    }

    /// @notice Codex P0 — `disableNewGames` semantic sugar. Active veya
    ///         Deprecated release'i ClaimsOnly'e taşır. claim/refund/expire/
    ///         retry fonksiyonları yine çalışır (orchestrator-side check).
    function disableNewGames(uint64 version) external onlyAdmin {
        ProtocolRelease storage r = _releases[version];
        if (r.version == 0) revert UnknownVersion();
        if (!_isValidTransition(r.status, Status.ClaimsOnly)) revert InvalidStatusTransition();

        Status oldStatus = r.status;
        r.status = Status.ClaimsOnly;
        emit StatusChanged(version, oldStatus, Status.ClaimsOnly, msg.sender);
    }

    function _isValidTransition(Status from, Status to) internal pure returns (bool) {
        if (from == to) return false;
        if (from == Status.Active)      return to == Status.Deprecated || to == Status.ClaimsOnly || to == Status.Frozen;
        if (from == Status.Deprecated)  return to == Status.ClaimsOnly  || to == Status.Frozen;
        if (from == Status.ClaimsOnly)  return to == Status.Frozen;
        return false; // Frozen sondur
    }

    // -----------------------------------------------------------------------
    // Admin transfer — 2-step (OpenZeppelin Ownable2Step pattern)
    // -----------------------------------------------------------------------

    function transferAdmin(address newAdmin) external onlyAdmin {
        if (newAdmin == address(0)) revert InvalidAddress();
        pendingAdmin = newAdmin;
        emit AdminTransferInitiated(admin, newAdmin);
    }

    function acceptAdmin() external {
        if (msg.sender != pendingAdmin) revert NotPendingAdmin();
        address previousAdmin = admin;
        admin = pendingAdmin;
        pendingAdmin = address(0);
        emit AdminTransferred(previousAdmin, admin);
    }

    // -----------------------------------------------------------------------
    // Views — agent boot preflight + TournamentOrchestrator gate
    // -----------------------------------------------------------------------

    /// @notice En son Active release'i döndürür. Hiçbir release Active
    ///         değilse revert eder (agent boot fail-fast).
    function getActiveRelease() external view returns (ProtocolRelease memory) {
        if (latestVersion == 0) revert NoActiveRelease();
        ProtocolRelease memory r = _releases[latestVersion];
        if (r.status != Status.Active) revert NoActiveRelease();
        return r;
    }

    function getRelease(uint64 version) external view returns (ProtocolRelease memory) {
        ProtocolRelease memory r = _releases[version];
        if (r.version == 0) revert UnknownVersion();
        return r;
    }

    /// @notice TournamentOrchestrator.createTournament burada okur.
    ///         Yalnızca KAYITLI + status==Active sürüm yeni oyun açabilir.
    ///         Existence-before-status: Status.Active enum default'u (0) olduğu için
    ///         kayıtsız sürüm de status==Active görünür; struct kendi version'ını
    ///         tuttuğundan version!=0 ön-koşulu kayıtsız sürümü reddeder (gate'in
    ///         sessizce devre dışı kalmasını engeller). Deprecated yeni oyun açMAZ.
    /// @dev    BACKCOMPAT — bu view orchestrator-identity'yi DOĞRULAMAZ; sadece
    ///         versiyon+status kapısıdır. Üretim gate'i artık
    ///         `isReadyForNewGamesFor(version, address(this))` kullanır (HIGH-1);
    ///         bu view doctor/registry-verify/backcompat için korunur.
    function isReadyForNewGames(uint64 version) external view returns (bool) {
        return _releases[version].version != 0 && _releases[version].status == Status.Active;
    }

    /// @notice HIGH-1 (Codex 2026-05-30) — orchestrator-bound versiyon kapısı.
    ///         `isReadyForNewGames` + `_releases[version].tournamentOrchestrator
    ///         == orchestrator`. TournamentOrchestrator.createTournament bunu
    ///         `address(this)` ile çağırır: registry'de V'ye kanonik bağlı
    ///         olmayan bir orchestrator (aynı V'ye bağlansa bile) yeni escrow
    ///         açAMAZ. Struct'taki `tournamentOrchestrator` alanı (write-only
    ///         claim) böylece gerçek bir on-chain rail olur.
    /// @param  version      orchestrator'ın bağlı olduğu protocolVersion
    /// @param  orchestrator çağıran orchestrator adresi (genelde address(this))
    function isReadyForNewGamesFor(uint64 version, address orchestrator)
        external
        view
        returns (bool)
    {
        ProtocolRelease storage r = _releases[version];
        return r.version != 0
            && r.status == Status.Active
            && r.tournamentOrchestrator == orchestrator;
    }

    /// @notice NF-1 (Codex+iç hard audit 2026-06-03) — sürümün KANONİK
    ///         tableSystem adresi. `TournamentOrchestrator.bindTable` registry
    ///         wire'lıyken `boundTable == canonicalTableSystem(protocolVersion)`
    ///         zorlar: kötü yaratıcı SAHTE bir TableSystem (sadece reverse-bind'i
    ///         kabul eden) bağlayıp `finalizeFromCallback` ile prize pool'u
    ///         çalAMAZ. Böylece struct'taki `tableSystem` alanı (write-only claim)
    ///         GERÇEK bir on-chain rail olur (createTournament'ın orchestrator
    ///         binding'inin tablo eşdeğeri).
    /// @dev    Kayıtsız sürüm (version==0) için adres(0) döner — orchestrator
    ///         guard'ı tıpkı createTournament gate'i gibi short-circuit eder
    ///         (kayıtsız sürümü createTournament zaten reddeder). Kayıtlı sürüm
    ///         lifecycle status'tan BAĞIMSIZ kanonik tabloyu döndürür: bir release
    ///         retired olsa bile tablo kimliği değişmez, yalnız YENİ-oyun açma
    ///         (isReadyForNewGames) kapanır.
    function canonicalTableSystem(uint64 version) external view returns (address) {
        return _releases[version].tableSystem;
    }

    /// @notice B4 (Codex gpt-5.6-sol 2026-07-16) — canonical orchestrator of a
    ///         version, status-INDEPENDENT (mirror of canonicalTableSystem). Used
    ///         by PointsRegistry so a RETIRED release's orchestrator can still
    ///         award points for its already-created in-flight tournaments: a
    ///         normal release rotation (register N+1 → N Deprecated) must NOT
    ///         silently zero every finisher's points on an in-flight release-N
    ///         tournament. This separates "settle existing games" authority
    ///         (identity only — returned here regardless of lifecycle status)
    ///         from "create new games" authority (isReadyForNewGamesFor, which
    ///         additionally requires Status.Active). Returns address(0) for an
    ///         unregistered version → the PointsRegistry writer-gate fails closed
    ///         (msg.sender is never address(0)), preserving the C-2 no-arbitrary-
    ///         writer property.
    function canonicalOrchestrator(uint64 version) external view returns (address) {
        return _releases[version].tournamentOrchestrator;
    }

    /// @notice C-2 (deep audit 2026-06-29) — true iff `systemAddr` is one of the 6
    ///         canonical MUTATOR systems of a REGISTERED `version`. TableSystem's
    ///         `authorizeSystem` consults this so a malicious table admin cannot
    ///         self-authorize an arbitrary EOA as a "system" and drive the
    ///         onlyAuthorizedSystem mutators (adjustChips/markSettled/endHand/...)
    ///         to rig finalize and drain the pool.
    /// @dev    Fail-closed: returns false for version 0 / unregistered and for
    ///         address(0). The verifiers, cardPointLookup, tournamentOrchestrator
    ///         (reaches TableSystem via bindTable/finalizeFromCallback, never the
    ///         onlyAuthorizedSystem path) and tableSystem itself are EXCLUDED —
    ///         only the 6 contracts that legitimately mutate table state qualify.
    function isCanonicalSystem(uint64 version, address systemAddr) external view returns (bool) {
        if (systemAddr == address(0)) return false;
        ProtocolRelease storage r = _releases[version];
        if (r.version == 0) return false; // unregistered → fail-closed
        return systemAddr == r.betSystem
            || systemAddr == r.dealSystem
            || systemAddr == r.decryptSystem
            || systemAddr == r.showdownSystem
            || systemAddr == r.showdownInvoker
            || systemAddr == r.handFlowRouter;
    }

    /// @notice CANONICAL claim-availability SIGNAL — off-chain/agent okur
    ///         (registry-verify.ts / doctor.ts), fund-blocking on-chain gate
    ///         DEĞİL. Kullanıcı kazancını/refund'unu HER zaman çekebilmeli:
    ///         escrow asla tuzaklanmaz; Frozen'da bile claimRefund +
    ///         withdrawPendingDeposit açık (orchestrator-side, registry'den
    ///         bağımsız). Bu view'i bir para yoluna kapı olarak bağlamak bir
    ///         fund-trap riskidir (registry admin yanlış status set ederse
    ///         kullanıcı parası kilitlenir) — KASTEN bağlanmadı. Sadece
    ///         "bu sürümde claim hâlâ anlamlı mı?" sinyali; agent UI/preflight
    ///         bunu okuyup kullanıcıyı bilgilendirir. (Frozen → false:
    ///         normal claim akışı bitti, yalnız emergency refund kaldı.)
    function areClaimsAllowed(uint64 version) external view returns (bool) {
        Status s = _releases[version].status;
        return s == Status.Active || s == Status.Deprecated || s == Status.ClaimsOnly;
    }

    /// @notice Tüm versiyonlar (iterate için).
    function allVersions() external view returns (uint64[] memory) {
        return _versions;
    }

    function versionCount() external view returns (uint256) {
        return _versions.length;
    }
}
