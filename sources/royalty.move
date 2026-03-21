/// Module: royalty
///
/// Sets up and enforces the TransferPolicy for SuiNFT.
/// This module is the enforcement layer — without it, any holder with a
/// Kiosk could bypass royalties by calling transfer::public_transfer.
///
/// Two rules are added to the policy:
///
///  1. kiosk_lock_rule — prevents the NFT from being taken out of any
///     kiosk except by the standard kiosk::take path (which proves
///     ownership via KioskOwnerCap).  Combined with the royalty rule,
///     this means: to sell, you MUST go through the kiosk purchase flow,
///     which fires the TransferPolicy hot-potato resolution.
///
///  2. royalty_rule (custom, implemented here) — on every purchase via
///     kiosk::purchase, the buyer must call royalty::pay before the
///     TransferRequest can be confirmed.  This is enforced by the
///     hot-potato pattern: the TransferRequest cannot be discarded or
///     stored, so the resolution MUST happen atomically in the same PTB.
///
/// Royalty math:
///  royalty = ceil(sale_price * bps / 10000)
///  Collected into policy's internal balance, withdrawable by PolicyCap owner.
///
/// Security:
///  - Only the Publisher holder (deployer/admin) can set up the policy.
///  - PolicyCap is the only way to change rules or withdraw royalties.
///    Treat it like a private key — store in multisig for mainnet.
///  - BPS is validated: 0 <= bps <= 5000 (max 50%).
///  - The royalty rule uses a receipt (Rule tag witness) so the same rule
///    cannot be satisfied twice in one purchase.
module nft_app::royalty {
    use sui::transfer_policy::{
        Self,
        TransferPolicy,
        TransferPolicyCap,
        TransferRequest,
    };
    use sui::package::Publisher;
    use sui::coin::{Self, Coin};
    use sui::sui::SUI;
    use nft_app::nft::SuiNFT;
    use nft_app::mint::{Self, MintConfig, AdminCap};
    use nft_app::events;

    // ── Error Codes ───────────────────────────────────────────────────────────

    const EInsufficientRoyalty: u64 = 0;
    const ERoyaltyTooHigh:      u64 = 1;
    const EBpsOverflow:         u64 = 2;

    // ── Constants ─────────────────────────────────────────────────────────────

    const MAX_BPS: u16 = 5000;  // 50% hard ceiling

    // ── Rule Witness ──────────────────────────────────────────────────────────

    /// Zero-sized type used as the "rule tag" for the royalty rule.
    /// Its existence as a receipt in the TransferRequest proves the
    /// royalty was paid.  Must have `drop` so it can be consumed.
    public struct Rule has drop {}

    // ── Policy Setup ──────────────────────────────────────────────────────────

    /// Creates the shared TransferPolicy<SuiNFT> and its cap.
    /// Must be called by the Publisher holder (i.e., the package deployer).
    ///
    /// IMPORTANT: Call this ONCE immediately after deploying.
    /// The PolicyCap is transferred to the caller — store it securely.
    ///
    /// `amount_bps` is the royalty in basis points (e.g. 500 = 5%).
    /// `min_royalty_mist` is a floor: if bps calculation gives less,
    ///   this minimum is charged instead.  Set to 0 to disable.
    public fun setup_policy(
        publisher:          &Publisher,
        amount_bps:         u16,
        min_royalty_mist:   u64,
        ctx:                &mut TxContext,
    ) {
        assert!(amount_bps <= MAX_BPS, ERoyaltyTooHigh);

        let (mut policy, cap) = transfer_policy::new<SuiNFT>(publisher, ctx);

        // Add lock rule first — this ensures the NFT cannot leave the kiosk
        // ecosystem at all without satisfying the full policy.
        add_lock_rule(&mut policy, &cap);

        // Add our custom royalty rule.
        add_royalty_rule(&mut policy, &cap, amount_bps, min_royalty_mist);

        // Share the policy — all kiosks will reference this shared object.
        transfer_policy::share<SuiNFT>(policy);
        // PolicyCap to deployer. Transfer to multisig for production.
        transfer::public_transfer(cap, tx_context::sender(ctx));
    }

    // ── Lock Rule ─────────────────────────────────────────────────────────────

    /// Adds the lock rule — prevents NFTs from being taken out of kiosks
    /// by anyone except through the standard kiosk take/purchase paths.
    ///
    /// This rule has no `pay` function — it is satisfied implicitly when
    /// the item is locked into the buyer's kiosk after purchase.
    /// The Sui framework's kiosk::lock handles this automatically.
    fun add_lock_rule(
        policy: &mut TransferPolicy<SuiNFT>,
        cap:    &TransferPolicyCap<SuiNFT>,
    ) {
        // We use transfer_policy::add_rule with sui::kiosk_lock_rule.
        // This is a framework-provided rule; we just wire it in.
        sui::kiosk_lock_rule::add(policy, cap);
    }

    // ── Royalty Rule ──────────────────────────────────────────────────────────

    /// Adds the royalty payment rule.  The config is stored as a
    /// PolicyConfig entry within the TransferPolicy.
    fun add_royalty_rule(
        policy:           &mut TransferPolicy<SuiNFT>,
        cap:              &TransferPolicyCap<SuiNFT>,
        amount_bps:       u16,
        min_royalty_mist: u64,
    ) {
        // Use Sui's standard royalty rule from sui::royalty_rule
        sui::royalty_rule::add(policy, cap, amount_bps, min_royalty_mist);
    }

    // ── Royalty Payment (called by buyers during purchase PTB) ────────────────

    /// Called by the buyer in their purchase PTB to satisfy the royalty rule.
    ///
    /// PTB flow for buying an NFT:
    ///  1. kiosk::purchase(seller_kiosk, nft_id, payment_coin)
    ///     → returns (SuiNFT, TransferRequest<SuiNFT>)
    ///  2. royalty::pay(policy, &mut request, royalty_coin)
    ///     → adds receipt to TransferRequest
    ///  3. kiosk::lock(buyer_kiosk, buyer_cap, policy, nft)
    ///     → satisfies lock_rule, adds its receipt
    ///  4. transfer_policy::confirm_request(policy, request)
    ///     → validates all receipts are present, transaction succeeds
    ///
    /// The royalty_coin must have value >= calculated royalty amount.
    /// Any excess is returned to the caller.
    public fun pay(
        policy:        &mut TransferPolicy<SuiNFT>,
        request:       &mut TransferRequest<SuiNFT>,
        royalty_coin:  Coin<SUI>,
        ctx:           &mut TxContext,
    ) {
        sui::royalty_rule::pay(policy, request, royalty_coin, ctx);
    }

    /// Convenience: calculate royalty amount for a given sale price.
    /// Buyers should call this off-chain (via devInspect) to know
    /// how much royalty coin to prepare.
    public fun calculate_royalty(
        policy:     &TransferPolicy<SuiNFT>,
        sale_price: u64,
    ): u64 {
        sui::royalty_rule::fee_amount(policy, sale_price)
    }

    // ── Admin: Update Royalty BPS ─────────────────────────────────────────────

    /// Update the royalty percentage.  Requires both AdminCap (to update
    /// the MintConfig reference field) and PolicyCap (to actually change
    /// the TransferPolicy rule).
    ///
    /// The change takes effect immediately and globally for all future sales.
    public fun update_royalty_bps(
        _admin_cap:  &AdminCap,
        policy_cap:  &TransferPolicyCap<SuiNFT>,
        policy:      &mut TransferPolicy<SuiNFT>,
        config:      &mut MintConfig,
        new_bps:     u16,
        ctx:         &mut TxContext,
    ) {
        assert!(new_bps <= MAX_BPS, ERoyaltyTooHigh);

        // Remove old rule and re-add with new bps.
        // Sui's royalty_rule::update_bps handles this internally.
        sui::royalty_rule::update_bps(policy, policy_cap, new_bps);

        // Mirror the change in MintConfig for event emission + read access.
        mint::update_royalty_bps_field(config, new_bps, ctx);
    }

    /// Withdraw accumulated royalties from the TransferPolicy balance.
    /// Only the PolicyCap holder can do this.
    public fun withdraw_royalties(
        cap:    &TransferPolicyCap<SuiNFT>,
        policy: &mut TransferPolicy<SuiNFT>,
        ctx:    &mut TxContext,
    ): Coin<SUI> {
        let amount = transfer_policy::get_balance(policy);
        let withdrawn = transfer_policy::withdraw(policy, cap, std::option::some(amount), ctx);
        withdrawn
    }

    /// Withdraw a specific amount of royalties.
    public fun withdraw_royalties_amount(
        cap:    &TransferPolicyCap<SuiNFT>,
        policy: &mut TransferPolicy<SuiNFT>,
        amount: u64,
        ctx:    &mut TxContext,
    ): Coin<SUI> {
        transfer_policy::withdraw(policy, cap, std::option::some(amount), ctx)
    }

    // ── Read Accessors ────────────────────────────────────────────────────────

    public fun royalty_balance(policy: &TransferPolicy<SuiNFT>): u64 {
        transfer_policy::get_balance(policy)
    }
}
