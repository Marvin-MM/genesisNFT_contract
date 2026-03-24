/// Module: nft
///
/// Defines the canonical SuiNFT object, its Display configuration, and
/// the package One-Time Witness.  This module is intentionally minimal —
/// it owns the *type*, nothing else.  Minting, royalties, traits, and
/// rental logic live in their own modules and interact through the
/// public(package) surface exposed here.
///
/// Security notes:
///  - SuiNFT intentionally does NOT have the `store` ability by default
///    so it cannot be freely transferred with transfer::public_transfer.
///    All movement MUST go through the Kiosk system, which enforces the
///    TransferPolicy (royalties, lock rules, etc.).
///    NOTE: Kiosk's lock/place functions require `store`, so we add it
///    but prevent direct public_transfer by requiring policy resolution.
///    The lock_rule in royalty.move ensures the NFT cannot leave a kiosk
///    without satisfying the TransferPolicy — that is the enforcement.
///  - `creator` is set at mint time and immutable; it cannot be spoofed
///    by a later caller.
///  - `created_at_epoch` uses tx_context::epoch which is the consensus
///    epoch — not a wall clock and not spoofable.
///  - `storage_type` encodes how to resolve the asset:
///      0 = external URL (original behaviour)
///      1 = on-chain SVG stored as a dynamic field (on_chain_storage.move)
///      2 = Walrus blob reference (on_chain_storage.move)
module nft_app::nft {
    use std::string::{Self, String};
    use sui::package;
    use sui::display;
    use nft_app::events;

    // ── Storage Type Constants ─────────────────────────────────────────────────

    /// Asset resolved via external URL (default).
    const STORAGE_URL:   u8 = 0;
    // Internal flag for Feature 6 (0: Not Set, 1: SVG, 2: Walrus)

    // ── One-Time Witness ──────────────────────────────────────────────────────

    /// NFT is the package OTW.  It is consumed in `init` to create the
    /// Publisher object, which is required for Display and TransferPolicy.
    public struct NFT has drop {}

    // ── Core Object ───────────────────────────────────────────────────────────

    /// SuiNFT is the on-chain asset.
    ///
    /// Fields are intentionally lean — rich metadata lives in dynamic
    /// fields (see traits.move) so the base object stays cheap.
    ///
    /// `key + store` are required for Kiosk compatibility.
    /// The lock_rule in royalty.move closes the free-transfer loophole
    /// that `store` would otherwise open.
    public struct SuiNFT has key, store {
        id:                UID,
        /// Human-readable name shown in wallets and explorers.
        name:              String,
        /// Short description (plain text, no HTML).
        description:       String,
        /// IPFS URI, HTTPS URL, "on-chain" marker, or "walrus://<id>".
        /// Updated by on_chain_storage.move via set_image_url().
        image_url:         String,
        /// Thumbnail URL used in list views (can equal image_url).
        thumbnail_url:     String,
        /// Original minter — immutable, set once.
        creator:           address,
        /// Serial number within the collection (1-indexed).
        token_id:          u64,
        /// Consensus epoch at mint time.
        created_at_epoch:  u64,
        /// How to resolve the media asset:
        ///   0 = URL, 1 = on-chain SVG, 2 = Walrus blob.
        storage_type:      u8,
    }

    // ── Init ──────────────────────────────────────────────────────────────────

    /// Called exactly once when the package is first published.
    /// Creates Publisher, configures Display, and sends both to the deployer.
    /// The Publisher is required by royalty.move to create the TransferPolicy.
    fun init(otw: NFT, ctx: &mut TxContext) {
        let publisher = package::claim(otw, ctx);

        // ── Display fields ────────────────────────────────────────────────────
        // Sui wallets and explorers use these key/value templates to render
        // the NFT.  Fields reference object fields with {field_name} syntax.
        let mut disp = display::new<SuiNFT>(&publisher, ctx);

        display::add(&mut disp, string::utf8(b"name"),          string::utf8(b"{name}"));
        display::add(&mut disp, string::utf8(b"description"),   string::utf8(b"{description}"));
        display::add(&mut disp, string::utf8(b"image_url"),     string::utf8(b"{image_url}"));
        display::add(&mut disp, string::utf8(b"thumbnail_url"), string::utf8(b"{thumbnail_url}"));
        display::add(&mut disp, string::utf8(b"creator"),       string::utf8(b"{creator}"));
        display::add(&mut disp, string::utf8(b"token_id"),      string::utf8(b"{token_id}"));
        // project_url and link are static — set them to your actual domain
        display::add(&mut disp, string::utf8(b"project_url"),   string::utf8(b"https://suinft-launchpad.vercel.app"));
        display::add(&mut disp, string::utf8(b"link"),          string::utf8(b"https://suinft-launchpad.vercel.app/nft/{token_id}"));

        display::update_version(&mut disp);

        // Transfer to deployer.  The Publisher is needed later to call
        // royalty::setup_policy so keep it safe — consider wrapping it
        // in a multisig or a governance module for mainnet.
        transfer::public_transfer(publisher, tx_context::sender(ctx));
        transfer::public_transfer(disp, tx_context::sender(ctx));
    }

    // ── Internal Constructor ───────────────────────────────────────────────────

    /// Creates a SuiNFT value.  Only callable within this package.
    /// The mint.move module is the only caller — it validates fee, supply
    /// cap, and pause state before calling this.
    public(package) fun create(
        name:             vector<u8>,
        description:      vector<u8>,
        image_url:        vector<u8>,
        thumbnail_url:    vector<u8>,
        token_id:         u64,
        ctx:              &mut TxContext,
    ): SuiNFT {
        SuiNFT {
            id:               object::new(ctx),
            name:             string::utf8(name),
            description:      string::utf8(description),
            image_url:        string::utf8(image_url),
            thumbnail_url:    string::utf8(thumbnail_url),
            creator:          tx_context::sender(ctx),
            token_id,
            created_at_epoch: tx_context::epoch(ctx),
            storage_type:     STORAGE_URL,
        }
    }

    // ── Burn ──────────────────────────────────────────────────────────────────

    /// Permanently destroy an NFT.
    ///
    /// IMPORTANT: This must only be called after the NFT has been taken
    /// out of the Kiosk using kiosk::take (which requires KioskOwnerCap).
    /// Never expose this as an entry function — callers must prove
    /// ownership via the kiosk ownership pattern in mint.move.
    public(package) fun burn(nft: SuiNFT, ctx: &TxContext) {
        let owner = tx_context::sender(ctx);
        let nft_id = object::uid_to_address(&nft.id);

        let SuiNFT {
            id, name: _, description: _, image_url: _, thumbnail_url: _,
            creator: _, token_id: _, created_at_epoch: _, storage_type: _,
        } = nft;

        events::emit_burned(nft_id, owner, tx_context::epoch(ctx));
        object::delete(id);
    }

    // ── Package-Visible Mutators (for on_chain_storage.move) ──────────────────

    /// Update the image_url field.  Called by on_chain_storage when storage
    /// strategy changes.  Package-visible only — users cannot call directly.
    public(package) fun set_image_url(nft: &mut SuiNFT, url: String) {
        nft.image_url = url;
    }

    /// Update the storage_type field.  Called by on_chain_storage.
    /// Valid values: 0 (URL), 1 (SVG), 2 (Walrus).
    public(package) fun set_storage_type(nft: &mut SuiNFT, t: u8) {
        nft.storage_type = t;
    }

    // ── Read-only Accessors ───────────────────────────────────────────────────
    // Needed by tests and by external composable contracts (e.g., a game
    // that needs to read the token_id before awarding XP).

    public fun name(nft: &SuiNFT): &String              { &nft.name }
    public fun description(nft: &SuiNFT): &String        { &nft.description }
    public fun image_url(nft: &SuiNFT): &String          { &nft.image_url }
    public fun thumbnail_url(nft: &SuiNFT): &String      { &nft.thumbnail_url }
    public fun creator(nft: &SuiNFT): address            { nft.creator }
    public fun token_id(nft: &SuiNFT): u64               { nft.token_id }
    public fun created_at_epoch(nft: &SuiNFT): u64       { nft.created_at_epoch }
    public fun id(nft: &SuiNFT): address                 { object::uid_to_address(&nft.id) }
    public fun storage_type(nft: &SuiNFT): u8            { nft.storage_type }

    /// Exposes a mutable borrow of the UID for dynamic field operations.
    /// `package` visibility — only traits.move uses this.
    public(package) fun uid_mut(nft: &mut SuiNFT): &mut UID { &mut nft.id }
    public fun uid_ref(nft: &SuiNFT): &UID                  { &nft.id }
}
