/// Module: royalty
///
/// Sets up and enforces the TransferPolicy for SuiNFT.
/// The `sui::kiosk::lock` feature enforces that assets cannot leave
/// a Kiosk except by standard purchase paths, preventing users
/// from transferring without satisfying the TransferPolicy.
///
/// This module implements a local Royalty rule since the standard rule
/// was extracted into an external package. It calculates royalty:
///
///  royalty = max(ceil(sale_price * bps / 10000), min_royalty_mist)
///
/// Security:
///  - Only the Publisher holder (deployer/admin) can set up the policy.
///  - PolicyCap is the only way to change rules or withdraw royalties.
///  - BPS is validated: 0 <= bps <= 5000 (max 50%).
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

    // ── Error Codes ───────────────────────────────────────────────────────────

    const EInsufficientRoyalty: u64 = 0;
    const ERoyaltyTooHigh:      u64 = 1;

    // ── Constants ─────────────────────────────────────────────────────────────

    const MAX_BPS: u16 = 5000;  // 50% hard ceiling

    // ── Rule Witness ──────────────────────────────────────────────────────────

    /// Zero-sized type used as the "rule tag" for the royalty rule.
    /// Its existence as a receipt in the TransferRequest proves the
    /// royalty was paid.  Must have `drop` so it can be consumed.
    public struct Rule has drop {}

    public struct RoyaltyConfig has store, drop {
        amount_bps: u16,
        min_royalty_mist: u64,
    }

    // ── Policy Setup ──────────────────────────────────────────────────────────

    /// Creates the shared TransferPolicy<SuiNFT> and its cap.
    /// Must be called by the Publisher holder (i.e., the package deployer).
    #[allow(lint(share_owned, self_transfer))]
    public fun setup_policy(
        publisher:          &Publisher,
        amount_bps:         u16,
        min_royalty_mist:   u64,
        ctx:                &mut TxContext,
    ) {
        assert!(amount_bps <= MAX_BPS, ERoyaltyTooHigh);

        let (mut policy, cap) = transfer_policy::new<SuiNFT>(publisher, ctx);

        // Add our custom royalty rule.
        add_royalty_rule(&mut policy, &cap, amount_bps, min_royalty_mist);

        // Share the policy — all kiosks will reference this shared object.
        sui::transfer::public_share_object(policy);
        
        // PolicyCap to deployer. Transfer to multisig for production.
        sui::transfer::public_transfer(cap, tx_context::sender(ctx));
    }

    // ── Royalty Rule ──────────────────────────────────────────────────────────

    /// Adds the royalty payment rule.
    fun add_royalty_rule(
        policy:           &mut TransferPolicy<SuiNFT>,
        cap:              &TransferPolicyCap<SuiNFT>,
        amount_bps:       u16,
        min_royalty_mist: u64,
    ) {
        transfer_policy::add_rule(
            Rule {},
            policy,
            cap,
            RoyaltyConfig { amount_bps, min_royalty_mist }
        );
    }

    // ── Royalty Payment ───────────────────────────────────────────────────────

    /// Called by the buyer in their purchase PTB to satisfy the royalty rule.
    #[allow(lint(self_transfer))]
    public fun pay(
        policy:        &mut TransferPolicy<SuiNFT>,
        request:       &mut TransferRequest<SuiNFT>,
        mut royalty_coin: Coin<SUI>,
        ctx:           &mut TxContext,
    ) {
        let paid = transfer_policy::paid(request);
        let amount = calculate_royalty(policy, paid);
        
        assert!(coin::value(&royalty_coin) >= amount, EInsufficientRoyalty);
        
        let fee = coin::split(&mut royalty_coin, amount, ctx);
        transfer_policy::add_to_balance(Rule {}, policy, fee);
        transfer_policy::add_receipt(Rule {}, request);
        
        // Return leftover to sender
        if (coin::value(&royalty_coin) > 0) {
            sui::transfer::public_transfer(royalty_coin, tx_context::sender(ctx));
        } else {
            coin::destroy_zero(royalty_coin);
        }
    }

    /// Convenience: calculate royalty amount for a given sale price.
    public fun calculate_royalty(
        policy:     &TransferPolicy<SuiNFT>,
        sale_price: u64,
    ): u64 {
        let config: &RoyaltyConfig = transfer_policy::get_rule<SuiNFT, Rule, RoyaltyConfig>(Rule {}, policy);
        let mut amount = (((sale_price as u128) * (config.amount_bps as u128)) / 10000u128) as u64;
        if (amount < config.min_royalty_mist) {
            amount = config.min_royalty_mist;
        };
        amount
    }

    // ── Admin: Update Royalty BPS ─────────────────────────────────────────────

    /// Update the royalty percentage.
    public fun update_royalty_bps(
        _admin_cap:  &AdminCap,
        policy_cap:  &TransferPolicyCap<SuiNFT>,
        policy:      &mut TransferPolicy<SuiNFT>,
        config:      &mut MintConfig,
        new_bps:     u16,
        ctx:         &mut TxContext,
    ) {
        assert!(new_bps <= MAX_BPS, ERoyaltyTooHigh);

        let min_royalty_mist = {
            let config: &RoyaltyConfig = transfer_policy::get_rule(Rule {}, policy);
            config.min_royalty_mist
        };
        transfer_policy::remove_rule<SuiNFT, Rule, RoyaltyConfig>(policy, policy_cap);
        transfer_policy::add_rule(Rule {}, policy, policy_cap, RoyaltyConfig {
            amount_bps: new_bps,
            min_royalty_mist,
        });

        // Mirror the change in MintConfig for event emission + read access.
        mint::update_royalty_bps_field(config, new_bps, ctx);
    }

    /// Withdraw accumulated royalties from the TransferPolicy balance.
    public fun withdraw_royalties(
        cap:    &TransferPolicyCap<SuiNFT>,
        policy: &mut TransferPolicy<SuiNFT>,
        ctx:    &mut TxContext,
    ): Coin<SUI> {
        transfer_policy::withdraw(policy, cap, std::option::none(), ctx)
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
}
