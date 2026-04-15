/// Module: reward_vault
///
/// Autonomous shared vault that holds the RewardMintCap and delegates
/// minting authority to the staking module.
///
/// Architecture Motivation:
///  - Originally, RewardMintCap was transferred to the deployer/admin.
///    This meant every reward claim required the admin to pass the cap
///    as a transaction argument — a centralised bottleneck that blocks
///    user-autonomous reward claiming.
///
///  - This module introduces a RewardVault shared object that holds the
///    cap internally. After calling `init_vault`, no individual address
///    holds minting authority. The vault is an autonomous on-chain entity.
///
///  - `mint_from_vault` is public(package), callable only by staking.move.
///    It performs the same mint the old claim_rewards did — but now users
///    can call staking::claim_rewards without any admin involvement.
///
/// Security invariants:
///  - Only one vault can ever be created (enforced by AdminCap + OTW guard
///    via the shared object existing; duplicates would share the same cap).
///  - `mint_from_vault` is package-visible only — external contracts cannot
///    call it directly.
///  - An optional `max_total_supply` ceiling prevents hyperinflation.
///    Set to 0 to disable the ceiling (uncapped minting).
///  - Admin can pause vault to halt new reward minting (emergency halt).
///  - Admin cannot withdraw or redirect minting — only pause/resume.
module nft_app::reward_vault {
    use nft_app::reward_token::{Self, RewardMintCap};
    use nft_app::mint::AdminCap;

    // ── Error Codes ───────────────────────────────────────────────────────────

    const EVaultPaused:      u64 = 0;
    const ESupplyCapReached: u64 = 1;

    // ── Shared Vault Object ───────────────────────────────────────────────────

    /// Shared object — holds RewardMintCap autonomously.
    /// Created once by the admin via `init_vault`.
    public struct RewardVault has key {
        id:               UID,
        /// The wrapped minting authority. No individual address holds this.
        cap:              RewardMintCap,
        /// Total NFTR minted from this vault (informational).
        total_minted:     u64,
        /// If > 0, `mint_from_vault` will abort once total_minted reaches this.
        /// Set to 0 for uncapped supply.
        max_total_supply: u64,
        /// When false, all minting is halted. Admin can pause/resume.
        active:           bool,
    }

    // ── Admin: Create Vault ───────────────────────────────────────────────────

    /// Accept the RewardMintCap from the admin and lock it into a shared vault.
    ///
    /// Call this immediately after deployment:
    ///   1. Admin holds RewardMintCap (from reward_token::init).
    ///   2. Admin calls `init_vault(admin_cap, reward_mint_cap, max_supply)`.
    ///   3. Vault is shared — admin no longer holds RewardMintCap.
    ///   4. Users can now call staking::claim_rewards autonomously.
    ///
    /// `max_total_supply = 0` means uncapped (use with caution on mainnet).
    public fun init_vault(
        _cap:             &AdminCap,
        reward_mint_cap:  RewardMintCap,
        max_total_supply: u64,
        ctx:              &mut TxContext,
    ) {
        let vault = RewardVault {
            id:               object::new(ctx),
            cap:              reward_mint_cap,
            total_minted:     0,
            max_total_supply,
            active:           true,
        };
        transfer::share_object(vault);
    }

    // ── Package-Visible Minting ───────────────────────────────────────────────

    /// Mint `amount` NFTR to `recipient` from the vault.
    ///
    /// Only callable from within the `nft_app` package (staking.move).
    /// Users cannot call this directly — they call staking::claim_rewards.
    public(package) fun mint_from_vault(
        vault:     &mut RewardVault,
        amount:    u64,
        recipient: address,
        ctx:       &mut TxContext,
    ) {
        assert!(vault.active, EVaultPaused);

        if (vault.max_total_supply > 0) {
            assert!(
                vault.total_minted + amount <= vault.max_total_supply,
                ESupplyCapReached,
            );
        };

        reward_token::mint_rewards(&mut vault.cap, amount, recipient, ctx);
        vault.total_minted = vault.total_minted + amount;
    }

    // ── Admin Controls ────────────────────────────────────────────────────────

    /// Pause or resume vault minting. Emergency use only.
    /// Does NOT alter existing stakes or pending reward accruals.
    public fun set_vault_active(
        _cap:   &AdminCap,
        vault:  &mut RewardVault,
        active: bool,
        _ctx:   &mut TxContext,
    ) {
        vault.active = active;
    }

    // ── Read Accessors ────────────────────────────────────────────────────────

    public fun is_active(vault: &RewardVault): bool            { vault.active }
    public fun total_minted(vault: &RewardVault): u64          { vault.total_minted }
    public fun max_total_supply(vault: &RewardVault): u64      { vault.max_total_supply }
    public fun total_supply(vault: &RewardVault): u64          { reward_token::total_supply(&vault.cap) }
}
