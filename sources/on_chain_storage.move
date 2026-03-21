/// Module: on_chain_storage
///
/// Feature 6 — Fully On-Chain Storage with Walrus Integration.
///
/// Provides two complementary storage strategies for SuiNFT media:
///
///  1. Direct on-chain SVG/bytes storage:
///     Raw asset bytes (≤ 64KB) are stored as a dynamic field on the NFT.
///     image_url is updated to the sentinel string "on-chain".
///     storage_type is set to 1.
///
///  2. Walrus blob reference:
///     A WalrusBlobRef struct (blob_id + availability epoch) is stored as
///     a dynamic field. image_url is set to "walrus://<blob_id>".
///     storage_type is set to 2. The Walrus gateway URL is constructed
///     client-side using the blob_id returned by get_walrus_blob_ref().
///
/// Security invariants:
///  - Both functions require KioskOwnerCap — only the NFT owner can change storage.
///  - SVG size is capped at 64KB to prevent gas-limit abuse.
///  - Walrus guaranteed_until must be > current epoch to avoid expired blobs.
///  - Switching between storage modes is allowed (old DF is replaced).
module nft_app::on_chain_storage {
    use std::string;
    use sui::kiosk::{Self, Kiosk, KioskOwnerCap};
    use sui::dynamic_field;
    use nft_app::nft::{Self, SuiNFT};
    use nft_app::events;

    // ── Error Codes ───────────────────────────────────────────────────────────

    const ENotKioskOwner:       u64 = 0;
    const ESvgTooLarge:         u64 = 1;
    const ESvgEmpty:            u64 = 2;
    const EWalrusBlobIdEmpty:   u64 = 3;
    const EWalrusExpired:       u64 = 4;

    // ── Constants ─────────────────────────────────────────────────────────────

    /// Maximum on-chain SVG size: 64KB.
    const MAX_SVG_BYTES: u64 = 65536;

    /// storage_type codes (mirrors nft.move)
    const STORAGE_SVG:    u8 = 1;
    const STORAGE_WALRUS: u8 = 2;

    // ── Dynamic Field Key Types ───────────────────────────────────────────────

    /// Key for raw on-chain SVG/byte data.
    public struct SvgDataKey has copy, store, drop {}

    /// Key for Walrus blob reference.
    public struct WalrusBlobKey has copy, store, drop {}

    // ── Walrus Blob Reference ─────────────────────────────────────────────────

    /// Stored as a dynamic field on the SuiNFT UID when using Walrus storage.
    public struct WalrusBlobRef has store, copy, drop {
        /// Walrus blob ID as returned by the Walrus publisher API.
        blob_id:          vector<u8>,
        /// Epoch at which this ref was registered on-chain.
        registered_epoch: u64,
        /// Walrus storage is guaranteed until at least this epoch.
        guaranteed_until: u64,
    }

    // ── On-Chain SVG Storage ──────────────────────────────────────────────────

    /// Store raw SVG/bytes on-chain as a dynamic field.
    ///
    /// The NFT must be in the caller's kiosk (proved via KioskOwnerCap).
    /// If SVG data already exists, it is replaced.
    /// image_url is updated to "on-chain" and storage_type to 1.
    public fun store_svg_data(
        kiosk:     &mut Kiosk,
        kiosk_cap: &KioskOwnerCap,
        nft_id:    ID,
        svg_bytes: vector<u8>,
        ctx:       &mut TxContext,
    ) {
        assert!(kiosk::has_access(kiosk, kiosk_cap), ENotKioskOwner);
        let byte_len = vector::length(&svg_bytes);
        assert!(byte_len > 0,           ESvgEmpty);
        assert!(byte_len <= MAX_SVG_BYTES, ESvgTooLarge);

        let nft = kiosk::borrow_mut<SuiNFT>(kiosk, kiosk_cap, nft_id);
        let uid = nft::uid_mut(nft);

        // Replace if already set
        if (dynamic_field::exists_(uid, SvgDataKey {})) {
            let _old: vector<u8> = dynamic_field::remove(uid, SvgDataKey {});
        };

        dynamic_field::add(uid, SvgDataKey {}, svg_bytes);
        nft::set_image_url(nft, string::utf8(b"on-chain"));
        nft::set_storage_type(nft, STORAGE_SVG);

        events::emit_storage_set(nft::id(nft), STORAGE_SVG, tx_context::epoch(ctx));
    }

    // ── Walrus Blob Reference Storage ─────────────────────────────────────────

    /// Store a Walrus blob reference on-chain.
    ///
    /// `blob_id` is the Walrus blob ID (non-empty bytes).
    /// `epoch_until` is the Walrus guaranteed availability epoch — must be
    /// strictly greater than the current epoch.
    /// image_url is updated to "walrus://<blob_id>" and storage_type to 2.
    public fun set_walrus_blob(
        kiosk:      &mut Kiosk,
        kiosk_cap:  &KioskOwnerCap,
        nft_id:     ID,
        blob_id:    vector<u8>,
        epoch_until: u64,
        ctx:        &mut TxContext,
    ) {
        assert!(kiosk::has_access(kiosk, kiosk_cap), ENotKioskOwner);
        assert!(!vector::is_empty(&blob_id),          EWalrusBlobIdEmpty);

        let current_epoch = tx_context::epoch(ctx);
        assert!(epoch_until > current_epoch,          EWalrusExpired);

        let nft = kiosk::borrow_mut<SuiNFT>(kiosk, kiosk_cap, nft_id);
        let uid = nft::uid_mut(nft);

        // Replace if already set
        if (dynamic_field::exists_(uid, WalrusBlobKey {})) {
            let _old: WalrusBlobRef = dynamic_field::remove(uid, WalrusBlobKey {});
        };

        // Build image_url: "walrus://<blob_id_as_string>"
        let mut url = string::utf8(b"walrus://");
        string::append(&mut url, string::utf8(blob_id));

        dynamic_field::add(uid, WalrusBlobKey {}, WalrusBlobRef {
            blob_id:          blob_id,
            registered_epoch: current_epoch,
            guaranteed_until: epoch_until,
        });

        nft::set_image_url(nft, url);
        nft::set_storage_type(nft, STORAGE_WALRUS);

        events::emit_storage_set(nft::id(nft), STORAGE_WALRUS, current_epoch);
    }

    // ── Read Accessors ────────────────────────────────────────────────────────

    /// Read the raw SVG bytes stored on-chain for this NFT.
    /// Aborts if no SVG data is stored.
    public fun get_svg_data(nft: &SuiNFT): &vector<u8> {
        dynamic_field::borrow<SvgDataKey, vector<u8>>(nft::uid_ref(nft), SvgDataKey {})
    }

    /// Read the Walrus blob reference for this NFT.
    /// Aborts if no Walrus blob is stored.
    public fun get_walrus_blob_ref(nft: &SuiNFT): &WalrusBlobRef {
        dynamic_field::borrow<WalrusBlobKey, WalrusBlobRef>(nft::uid_ref(nft), WalrusBlobKey {})
    }

    /// Returns true if on-chain SVG data exists.
    public fun has_svg_data(nft: &SuiNFT): bool {
        dynamic_field::exists_(nft::uid_ref(nft), SvgDataKey {})
    }

    /// Returns true if a Walrus blob reference exists.
    public fun has_walrus_blob(nft: &SuiNFT): bool {
        dynamic_field::exists_(nft::uid_ref(nft), WalrusBlobKey {})
    }

    public fun blob_id(ref: &WalrusBlobRef): &vector<u8>    { &ref.blob_id }
    public fun guaranteed_until(ref: &WalrusBlobRef): u64   { ref.guaranteed_until }
    public fun registered_epoch(ref: &WalrusBlobRef): u64   { ref.registered_epoch }
}
