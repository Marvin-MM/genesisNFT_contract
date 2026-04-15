/// Module: multisig_admin
///
/// Phase 2 — Decentralized Multi-Signature Administrative Framework.
///
/// Architecture:
///  - MultiSigAdminCap (shared): holds signers, threshold, and proposals.
///  - AdminProposal (stored in a Table): tracks action, votes, executed flag.
///  - AdminAction (enum): strongly-typed set of governable parameter changes.
///
/// Workflow:
///  1. A signer calls propose_<action>() — creates a typed proposal.
///  2. Other signers call vote() to approve or retract their vote.
///  3. Any caller invokes execute_<action>() which:
///       a. Verifies vote_count >= threshold.
///       b. Marks the proposal executed (replay-proof).
///       c. Returns the approved value — the calling module applies it.
///
/// Security:
///  - Only addresses in the signers set may propose or vote.
///  - Proposals are one-time: executed=true prevents re-execution.
///  - The AdminAction enum is an open API — each variant is a public
///    constructor so other modules in the package can create typed actions.
///  - The MultiSigAdminCap can be made shared or held by any address.
///
module nft_app::multisig_admin {
    use sui::table::{Self, Table};
    use nft_app::events;

    // ── Error Codes ───────────────────────────────────────────────────────────

    const ESignerNotFound:    u64 = 0;
    const EProposalNotPassed: u64 = 2;
    const EProposalExecuted:  u64 = 3;
    const EActionMismatch:    u64 = 4;
    const ENotSigner:         u64 = 5;

    // ── Actions ───────────────────────────────────────────────────────────────

    /// Strongly-typed enum of all governable parameters.
    /// Variants are public so other package modules can construct them.
    public enum AdminAction has store, copy, drop {
        UpdateMintFee(u64),
        SetPaused(bool),
        UpdateRoyaltyBps(u16),
        SetStakingRewardRate(u64),
        SetStakingActive(bool),
        SetRentalPlatformFee(u16),
        SetMarketplacePlatformFee(u16),
    }

    // ── Structs ───────────────────────────────────────────────────────────────

    /// Shared governance object — holds all proposals and signer config.
    public struct MultiSigAdminCap has key {
        id:        UID,
        /// Authorised signers. Order does not matter.
        signers:   vector<address>,
        /// Minimum number of yes-votes required to execute a proposal.
        threshold: u64,
        /// Map from proposal ID to its data.
        proposals: Table<ID, AdminProposal>,
    }

    public struct AdminProposal has store {
        proposal_id: ID,
        action:      AdminAction,
        proposer:    address,
        vote_count:  u64,
        executed:    bool,
        /// Addresses that have voted yes.
        votes:       vector<address>,
    }

    // ── Public Action Constructors ────────────────────────────────────────────
    // These allow other package modules to construct typed AdminAction values.

    public fun action_update_mint_fee(fee: u64): AdminAction          { AdminAction::UpdateMintFee(fee) }
    public fun action_set_paused(paused: bool): AdminAction           { AdminAction::SetPaused(paused) }
    public fun action_update_royalty_bps(bps: u16): AdminAction       { AdminAction::UpdateRoyaltyBps(bps) }
    public fun action_set_staking_rate(rate: u64): AdminAction        { AdminAction::SetStakingRewardRate(rate) }
    public fun action_set_staking_active(active: bool): AdminAction   { AdminAction::SetStakingActive(active) }
    public fun action_set_rental_fee(bps: u16): AdminAction           { AdminAction::SetRentalPlatformFee(bps) }
    public fun action_set_marketplace_fee(bps: u16): AdminAction      { AdminAction::SetMarketplacePlatformFee(bps) }

    // ── Create MultiSig ───────────────────────────────────────────────────────

    /// Creates and returns a MultiSigAdminCap.
    /// The caller decides whether to share it or keep it owned.
    /// For decentralised governance, call transfer::share_object on the result.
    public fun create_multisig(
        signers:   vector<address>,
        threshold: u64,
        ctx:       &mut TxContext,
    ): MultiSigAdminCap {
        MultiSigAdminCap {
            id:        object::new(ctx),
            signers,
            threshold,
            proposals: table::new(ctx),
        }
    }

    /// Creates and immediately shares a MultiSigAdminCap.
    /// This is the recommended entry point for deployment PTBs.
    public fun create_and_share_multisig(
        signers:   vector<address>,
        threshold: u64,
        ctx:       &mut TxContext,
    ) {
        transfer::share_object(create_multisig(signers, threshold, ctx));
    }

    // ── Propose ───────────────────────────────────────────────────────────────

    /// A signer submits a new proposal. They automatically vote yes.
    /// Returns the proposal ID (an ID derived from a fresh UID).
    public fun propose(
        cap:    &mut MultiSigAdminCap,
        action: AdminAction,
        ctx:    &mut TxContext,
    ): ID {
        let sender = tx_context::sender(ctx);
        assert!(vector::contains(&cap.signers, &sender), ESignerNotFound);

        let uid    = object::new(ctx);
        let pid    = object::uid_to_inner(&uid);
        object::delete(uid);

        let mut votes = vector::empty<address>();
        vector::push_back(&mut votes, sender);

        table::add(&mut cap.proposals, pid, AdminProposal {
            proposal_id: pid,
            action,
            proposer:    sender,
            vote_count:  1,
            executed:    false,
            votes,
        });
        events::emit_multisig_proposal_created(
            object::id_to_address(&pid),
            sender,
            tx_context::epoch(ctx),
        );
        pid
    }

    // ── Vote ──────────────────────────────────────────────────────────────────

    /// Cast or retract a vote.
    /// `approve = true` → add vote; `approve = false` → retract vote.
    public fun vote(
        cap:         &mut MultiSigAdminCap,
        proposal_id: ID,
        approve:     bool,
        ctx:         &mut TxContext,
    ) {
        let sender = tx_context::sender(ctx);
        assert!(vector::contains(&cap.signers, &sender), ENotSigner);

        let proposal = table::borrow_mut(&mut cap.proposals, proposal_id);
        assert!(!proposal.executed, EProposalExecuted);

        let has_voted = vector::contains(&proposal.votes, &sender);

        if (approve && !has_voted) {
            vector::push_back(&mut proposal.votes, sender);
            proposal.vote_count = proposal.vote_count + 1;
        } else if (!approve && has_voted) {
            let (_, idx) = vector::index_of(&proposal.votes, &sender);
            vector::remove(&mut proposal.votes, idx);
            proposal.vote_count = proposal.vote_count - 1;
        };
        let current_count = proposal.vote_count;
        let pid = proposal.proposal_id;
        events::emit_multisig_voted(
            object::id_to_address(&pid),
            sender,
            approve,
            current_count,
            tx_context::epoch(ctx),
        );
    }

    // ── Execute helpers ───────────────────────────────────────────────────────

    /// Internal: verifies threshold, marks executed, emits execution event.
    fun execute_internal(
        cap:             &mut MultiSigAdminCap,
        proposal_id:     ID,
        expected_action: AdminAction,
        ctx:             &TxContext,
    ) {
        let proposal = table::borrow_mut(&mut cap.proposals, proposal_id);
        assert!(!proposal.executed,                   EProposalExecuted);
        assert!(proposal.vote_count >= cap.threshold, EProposalNotPassed);
        assert!(proposal.action == expected_action,   EActionMismatch);
        proposal.executed = true;
        events::emit_multisig_executed(
            object::id_to_address(&proposal_id),
            tx_context::sender(ctx),
            tx_context::epoch(ctx),
        );
    }

    // ── Typed Execute Functions ───────────────────────────────────────────────
    // Each function asserts the proposal action matches the calling context.

    public fun execute_update_mint_fee(
        cap:          &mut MultiSigAdminCap,
        proposal_id:  ID,
        expected_fee: u64,
        ctx:          &TxContext,
    ) {
        execute_internal(cap, proposal_id, AdminAction::UpdateMintFee(expected_fee), ctx);
    }

    public fun execute_set_paused(
        cap:            &mut MultiSigAdminCap,
        proposal_id:    ID,
        expected_value: bool,
        ctx:            &TxContext,
    ) {
        execute_internal(cap, proposal_id, AdminAction::SetPaused(expected_value), ctx);
    }

    public fun execute_update_royalty_bps(
        cap:          &mut MultiSigAdminCap,
        proposal_id:  ID,
        expected_bps: u16,
        ctx:          &TxContext,
    ) {
        execute_internal(cap, proposal_id, AdminAction::UpdateRoyaltyBps(expected_bps), ctx);
    }

    public fun execute_set_staking_rate(
        cap:           &mut MultiSigAdminCap,
        proposal_id:   ID,
        expected_rate: u64,
        ctx:           &TxContext,
    ) {
        execute_internal(cap, proposal_id, AdminAction::SetStakingRewardRate(expected_rate), ctx);
    }

    public fun execute_set_staking_active(
        cap:            &mut MultiSigAdminCap,
        proposal_id:    ID,
        expected_value: bool,
        ctx:            &TxContext,
    ) {
        execute_internal(cap, proposal_id, AdminAction::SetStakingActive(expected_value), ctx);
    }

    public fun execute_set_rental_fee(
        cap:          &mut MultiSigAdminCap,
        proposal_id:  ID,
        expected_bps: u16,
        ctx:          &TxContext,
    ) {
        execute_internal(cap, proposal_id, AdminAction::SetRentalPlatformFee(expected_bps), ctx);
    }

    public fun execute_set_marketplace_fee(
        cap:          &mut MultiSigAdminCap,
        proposal_id:  ID,
        expected_bps: u16,
        ctx:          &TxContext,
    ) {
        execute_internal(cap, proposal_id, AdminAction::SetMarketplacePlatformFee(expected_bps), ctx);
    }

    // ── Read Accessors ────────────────────────────────────────────────────────

    public fun threshold(cap: &MultiSigAdminCap): u64       { cap.threshold }
    public fun signers(cap: &MultiSigAdminCap): &vector<address> { &cap.signers }

    public fun proposal_vote_count(cap: &MultiSigAdminCap, proposal_id: ID): u64 {
        table::borrow(&cap.proposals, proposal_id).vote_count
    }

    public fun proposal_executed(cap: &MultiSigAdminCap, proposal_id: ID): bool {
        table::borrow(&cap.proposals, proposal_id).executed
    }

    public fun is_signer(cap: &MultiSigAdminCap, addr: address): bool {
        vector::contains(&cap.signers, &addr)
    }
}
