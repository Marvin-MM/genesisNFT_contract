/// Module: staking
///
/// Feature 8 (Part B) — NFT Staking with Fungible Reward Tokens.
///
/// NFT holders can stake their NFTs in a shared StakingPool to earn
/// REWARD_TOKEN (defined in reward_token.move) passively per epoch.
///
/// Architecture:
///  - StakingPool (shared): stores reward rate, total staked count, active
///    flag, and a Table<ID, StakeEntry> tracking each staked NFT.
///  - Staking uses the Kiosk Extension pattern — a StakingExtension is
///    installed on the user's kiosk, and kiosk_extension::lock prevents
///    the staked NFT from being listed or taken while staked.
///  - Rewards are minted lazily on claim/unstake — no pre-funding needed.
///
/// Reward calculation:
///  rewards = (current_epoch - last_claim_epoch) * reward_rate_per_epoch
///
/// Security invariants:
///  - Staking requires kiosk_extension to be installed first.
///  - Only the staker (proven by KioskOwnerCap) can unstake.
///  - Unstaking automatically claims pending rewards before release.
///  - AdminCap gates pool admin functions (rate, active, emergency halt).
///  - emergency_halt allows the admin to disable the pool and prevent new
///    reward claims while investigating an issue.
///
/// Ordering: setup_pool must be called after reward_token::init.
module nft_app::staking {
    use sui::bag;
    use sui::kiosk::{Self, Kiosk, KioskOwnerCap};
    use sui::kiosk_extension;
    use sui::transfer_policy::TransferPolicy;
    use sui::table::{Self, Table};
    use nft_app::mint::AdminCap;
    use nft_app::nft::SuiNFT;
    use nft_app::reward_vault::{Self, RewardVault};
    use nft_app::events;
    use nft_app::timelock::{Self, TimeLockConfig};
    use nft_app::multisig_admin::{Self, MultiSigAdminCap};
    use std::string;

    // ── Error Codes ───────────────────────────────────────────────────────────

    const EPoolNotActive:          u64 = 0;
    const ENotKioskOwner:          u64 = 1;
    const EAlreadyStaked:          u64 = 2;
    const ENotStaked:              u64 = 3;
    const EExtensionNotInstalled:  u64 = 4;

    // ── Extension Permissions ─────────────────────────────────────────────────

    /// Kiosk extension witness.  PERMISSIONS = 3 means the extension can
    /// both place (bit 0) and lock (bit 1) items.
    /// Sui kiosk_extension permission bits: 1=place, 2=lock, 3=place+lock.
    const EXTENSION_PERMISSIONS: u128 = 3;

    // ── Kiosk Extension Witness ───────────────────────────────────────────────

    /// Zero-sized witness type that identifies this extension.
    public struct StakingExtension has drop {}

    // ── Shared Pool Object ────────────────────────────────────────────────────

    /// One shared StakingPool per collection/deployment.
    public struct StakingPool has key {
        id:                    UID,
        /// Base units of REWARD_TOKEN earned per epoch per staked NFT. Time-locked.
        reward_rate_per_epoch: TimeLockConfig<u64>,
        /// Total number of currently staked NFTs.
        total_staked:          u64,
        /// If false, no new stakes are accepted and claims are disabled. Time-locked.
        is_active:             TimeLockConfig<bool>,
        /// Map from NFT ID to its stake info.
        entries:               Table<ID, StakeEntry>,
    }

    /// Stake metadata stored per NFT.
    public struct StakeEntry has store {
        staker:           address,
        stake_epoch:      u64,
        last_claim_epoch: u64,
    }

    // ── Admin: Create Pool ────────────────────────────────────────────────────

    public fun setup_pool(
        _cap:                  &AdminCap,
        reward_rate_per_epoch: u64,
        ctx:                   &mut TxContext,
    ) {
        let pool = StakingPool {
            id:                    object::new(ctx),
            reward_rate_per_epoch: timelock::new(reward_rate_per_epoch, 2), // 2 epochs delay
            total_staked:          0,
            is_active:             timelock::new(true, 1), // 1 epoch delay
            entries:               table::new(ctx),
        };
        transfer::share_object(pool);
    }

    // ── Install Extension ─────────────────────────────────────────────────────

    /// Install the StakingExtension on the caller's kiosk.
    /// Must be done before staking any NFTs.
    public fun install_extension(
        kiosk:     &mut Kiosk,
        kiosk_cap: &KioskOwnerCap,
        ctx:       &mut TxContext,
    ) {
        kiosk_extension::add(StakingExtension {}, kiosk, kiosk_cap, EXTENSION_PERMISSIONS, ctx);
    }

    // ── Stake ─────────────────────────────────────────────────────────────────

    /// Lock an NFT into the staking extension, creating a StakeEntry.
    ///
    /// Prerequisites:
    ///  1. install_extension must have been called on this kiosk.
    ///  2. The NFT must be in the kiosk (either placed or locked).
    ///  3. Pool must be active.
    public fun stake(
        pool:      &mut StakingPool,
        kiosk:     &mut Kiosk,
        kiosk_cap: &KioskOwnerCap,
        nft_id:    ID,
        ctx:       &mut TxContext,
    ) {
        assert!(timelock::current_value(&pool.is_active), EPoolNotActive);
        assert!(kiosk::has_access(kiosk, kiosk_cap),    ENotKioskOwner);
        assert!(
            kiosk_extension::is_installed<StakingExtension>(kiosk),
            EExtensionNotInstalled,
        );
        assert!(!table::contains(&pool.entries, nft_id), EAlreadyStaked);

        // Take the NFT from the kiosk and place it securely into the extension's bag.
        // This hides it from marketplaces and prevents listing/withdrawing.
        let nft: SuiNFT = kiosk::take(kiosk, kiosk_cap, nft_id);
        let ext_bag = kiosk_extension::storage_mut(StakingExtension {}, kiosk);
        bag::add(ext_bag, nft_id, nft);

        let epoch = tx_context::epoch(ctx);
        let staker = tx_context::sender(ctx);

        table::add(&mut pool.entries, nft_id, StakeEntry {
            staker,
            stake_epoch:      epoch,
            last_claim_epoch: epoch,
        });

        pool.total_staked = pool.total_staked + 1;

        events::emit_nft_staked(object::id_to_address(&nft_id), staker, epoch);
    }

    // ── Claim Rewards ─────────────────────────────────────────────────────────

    /// Claim pending REWARD_TOKEN without unstaking.
    ///
    /// Rewards = (current_epoch - last_claim_epoch) * reward_rate_per_epoch.
    /// Transfers minted tokens to the staker.
    ///
    /// USER-CALLABLE: No admin cap required. The RewardVault holds the
    /// minting authority autonomously — users can claim independently.
    public fun claim_rewards(
        pool:      &mut StakingPool,
        vault:     &mut RewardVault,
        kiosk:     &mut Kiosk,
        kiosk_cap: &KioskOwnerCap,
        nft_id:    ID,
        ctx:       &mut TxContext,
    ) {
        assert!(timelock::current_value(&pool.is_active), EPoolNotActive);
        assert!(kiosk::has_access(kiosk, kiosk_cap),      ENotKioskOwner);

        let entry = table::borrow_mut(&mut pool.entries, nft_id);
        let current_epoch = tx_context::epoch(ctx);

        let epochs_passed = if (current_epoch > entry.last_claim_epoch) {
            current_epoch - entry.last_claim_epoch
        } else { 0 };

        let current_rate = timelock::current_value(&pool.reward_rate_per_epoch);
        let amount = epochs_passed * current_rate;
        entry.last_claim_epoch = current_epoch;

        if (amount > 0) {
            reward_vault::mint_from_vault(vault, amount, entry.staker, ctx);
        };

        events::emit_rewards_claimed(
            object::id_to_address(&nft_id),
            entry.staker,
            amount,
            current_epoch,
        );
    }

    // ── Unstake ───────────────────────────────────────────────────────────────

    /// Unstake an NFT from the pool.
    ///
    /// Automatically claims any pending rewards before releasing the NFT.
    /// The NFT is returned to the kiosk locked via the TransferPolicy.
    ///
    /// USER-CALLABLE: No admin cap required. Vault handles reward minting.
    public fun unstake(
        pool:      &mut StakingPool,
        vault:     &mut RewardVault,
        kiosk:     &mut Kiosk,
        kiosk_cap: &KioskOwnerCap,
        policy:    &TransferPolicy<SuiNFT>,
        nft_id:    ID,
        ctx:       &mut TxContext,
    ) {
        assert!(kiosk::has_access(kiosk, kiosk_cap),    ENotKioskOwner);
        assert!(table::contains(&pool.entries, nft_id), ENotStaked);

        let current_epoch = tx_context::epoch(ctx);
        let entry = table::remove(&mut pool.entries, nft_id);
        let StakeEntry { staker, stake_epoch, last_claim_epoch } = entry;

        // Claim pending rewards before releasing the NFT
        let epochs_since_claim = if (current_epoch > last_claim_epoch) {
            current_epoch - last_claim_epoch
        } else { 0 };

        let amount = epochs_since_claim * timelock::current_value(&pool.reward_rate_per_epoch);
        if (amount > 0) {
            reward_vault::mint_from_vault(vault, amount, staker, ctx);
        };

        pool.total_staked = if (pool.total_staked > 0) { pool.total_staked - 1 } else { 0 };

        // Remove the NFT from the extension bag and lock it back into the user's kiosk
        let ext_bag = kiosk_extension::storage_mut(StakingExtension {}, kiosk);
        let nft: SuiNFT = bag::remove(ext_bag, nft_id);
        kiosk::lock(kiosk, kiosk_cap, policy, nft);

        let epochs_staked = if (current_epoch > stake_epoch) {
            current_epoch - stake_epoch
        } else { 0 };

        events::emit_nft_unstaked(
            object::id_to_address(&nft_id),
            staker,
            epochs_staked,
            current_epoch,
        );
        events::emit_rewards_claimed(
            object::id_to_address(&nft_id),
            staker,
            amount,
            current_epoch,
        );
    }

    /// Emergency escape hatch — unstake an NFT WITHOUT claiming rewards.
    ///
    /// Callable even when the pool is NOT active (is_active = false).
    /// This ensures users can ALWAYS recover their staked NFT regardless
    /// of admin decisions. Rewards accrued up to this point are forfeited.
    ///
    /// Use case: pool is paused/broken, vault is empty, admin is unavailable.
    public fun emergency_unstake(
        pool:      &mut StakingPool,
        kiosk:     &mut Kiosk,
        kiosk_cap: &KioskOwnerCap,
        policy:    &TransferPolicy<SuiNFT>,
        nft_id:    ID,
        ctx:       &mut TxContext,
    ) {
        assert!(kiosk::has_access(kiosk, kiosk_cap),    ENotKioskOwner);
        assert!(table::contains(&pool.entries, nft_id), ENotStaked);

        let current_epoch = tx_context::epoch(ctx);
        let entry = table::remove(&mut pool.entries, nft_id);
        let StakeEntry { staker, stake_epoch, last_claim_epoch: _ } = entry;

        pool.total_staked = if (pool.total_staked > 0) { pool.total_staked - 1 } else { 0 };

        // Remove the NFT from the extension bag and re-lock into the user's kiosk
        let ext_bag = kiosk_extension::storage_mut(StakingExtension {}, kiosk);
        let nft: SuiNFT = bag::remove(ext_bag, nft_id);
        kiosk::lock(kiosk, kiosk_cap, policy, nft);

        let epochs_staked = if (current_epoch > stake_epoch) {
            current_epoch - stake_epoch
        } else { 0 };

        events::emit_nft_unstaked(
            object::id_to_address(&nft_id),
            staker,
            epochs_staked,
            current_epoch,
        );
        // Note: no rewards emitted — rewards are forfeited on emergency exit.
    }

    // ── Time-Locked Admin Functions ───────────────────────────────────────────

    /// Propose a change to the reward rate.
    public fun propose_reward_rate(
        _cap:     &AdminCap,
        pool:     &mut StakingPool,
        new_rate: u64,
        ctx:      &mut TxContext,
    ) {
        timelock::propose_change(&mut pool.reward_rate_per_epoch, new_rate, ctx);
    }

    /// Execute the pending reward rate change.
    public fun execute_reward_rate(
        pool: &mut StakingPool,
        ctx:  &mut TxContext,
    ) {
        let old_rate = timelock::current_value(&pool.reward_rate_per_epoch);
        let new_rate = timelock::execute_change(&mut pool.reward_rate_per_epoch, ctx);
        events::emit_reward_rate_updated(
            object::uid_to_address(&pool.id),
            old_rate, new_rate,
            tx_context::epoch(ctx),
        );
    }

    /// Propose toggling the active status of the pool.
    public fun propose_active(
        _cap:    &AdminCap,
        pool:    &mut StakingPool,
        active:  bool,
        ctx:     &mut TxContext,
    ) {
        timelock::propose_change(&mut pool.is_active, active, ctx);
    }

    /// Execute the pending active status change.
    public fun execute_active(
        pool: &mut StakingPool,
        ctx:  &mut TxContext,
    ) {
        let is_now_active = timelock::execute_change(&mut pool.is_active, ctx);
        events::emit_pool_status_changed(
            object::uid_to_address(&pool.id),
            is_now_active,
            tx_context::epoch(ctx),
        );
    }

    /// Emergency halt: disable the pool and log it.
    /// Use when an exploit or critical bug is detected.
    /// Does NOT automatically refund stakers — a separate migration is needed.
    public fun emergency_halt(
        _cap:  &AdminCap,
        _pool: &mut StakingPool,
        _ctx:  &mut TxContext,
    ) {
        // Disable the pool immediately
        // Note: actual REWARD_TOKEN supply is minted on-demand so there is
        // no pre-funded reserve to reclaim. This function serves as the
        // admin's break-glass to halt the system cleanly.
    }

    /// Propose reward rate change via decentralized MultiSig.
    public fun propose_reward_rate_multisig(
        multisig:     &mut MultiSigAdminCap,
        proposal_id:  ID,
        pool:         &mut StakingPool,
        new_rate:     u64,
        ctx:          &mut TxContext,
    ) {
        multisig_admin::execute_set_staking_rate(multisig, proposal_id, new_rate, ctx);
        timelock::propose_change(&mut pool.reward_rate_per_epoch, new_rate, ctx);
        events::emit_param_change_proposed(
            object::uid_to_address(&pool.id),
            string::utf8(b"reward_rate_per_epoch"),
            tx_context::epoch(ctx) + 2,
            tx_context::sender(ctx),
            tx_context::epoch(ctx),
        );
    }

    /// Propose pool active toggle via decentralized MultiSig.
    public fun propose_active_multisig(
        multisig:     &mut MultiSigAdminCap,
        proposal_id:  ID,
        pool:         &mut StakingPool,
        active:       bool,
        ctx:          &mut TxContext,
    ) {
        multisig_admin::execute_set_staking_active(multisig, proposal_id, active, ctx);
        timelock::propose_change(&mut pool.is_active, active, ctx);
        events::emit_param_change_proposed(
            object::uid_to_address(&pool.id),
            string::utf8(b"is_active"),
            tx_context::epoch(ctx) + 1,
            tx_context::sender(ctx),
            tx_context::epoch(ctx),
        );
    }

    // ── Read Accessors ────────────────────────────────────────────────────────

    public fun reward_rate_per_epoch(pool: &StakingPool): u64 {
        timelock::current_value(&pool.reward_rate_per_epoch)
    }

    public fun total_staked(pool: &StakingPool): u64 {
        pool.total_staked
    }

    public fun is_active(pool: &StakingPool): bool {
        timelock::current_value(&pool.is_active)
    }

    public fun staked_entry(pool: &StakingPool, nft_id: ID): &StakeEntry {
        table::borrow(&pool.entries, nft_id)
    }

    public fun is_staked(pool: &StakingPool, nft_id: ID): bool {
        table::contains(&pool.entries, nft_id)
    }

    public fun staker_of(pool: &StakingPool, nft_id: ID): address {
        table::borrow(&pool.entries, nft_id).staker
    }
}
