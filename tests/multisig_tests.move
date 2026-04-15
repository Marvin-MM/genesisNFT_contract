#[test_only]
module nft_app::multisig_tests {
    use sui::test_scenario::{Self as ts};
    use nft_app::multisig_admin::{Self};

    const SIGNER_1: address = @0x111;
    const SIGNER_2: address = @0x222;
    const SIGNER_3: address = @0x333;
    const NON_SIGNER: address = @0x444;

    #[test]
    fun test_multisig_flow() {
        let mut scenario = ts::begin(SIGNER_1);
        
        // 1. Create and share MultiSig with threshold 2
        ts::next_tx(&mut scenario, SIGNER_1);
        {
            let mut signers = vector::empty<address>();
            vector::push_back(&mut signers, SIGNER_1);
            vector::push_back(&mut signers, SIGNER_2);
            vector::push_back(&mut signers, SIGNER_3);

            multisig_admin::create_and_share_multisig(signers, 2, ts::ctx(&mut scenario));
        };

        // 2. Signer 1 proposes an action
        ts::next_tx(&mut scenario, SIGNER_1);
        let proposal_id;
        {
            let mut cap = ts::take_shared<multisig_admin::MultiSigAdminCap>(&scenario);
            let action = multisig_admin::action_set_paused(true);
            proposal_id = multisig_admin::propose(&mut cap, action, ts::ctx(&mut scenario));
            ts::return_shared(cap);
        };

        // 3. Early execution should fail because threshold is 2, currently 1 vote (from proposer)
        // We cannot test EProposalNotPassed easily without `expected_failure` strictly on the executing call, 
        // so we'll just cast the second vote.

        // 4. Signer 2 votes Yes
        ts::next_tx(&mut scenario, SIGNER_2);
        {
            let mut cap = ts::take_shared<multisig_admin::MultiSigAdminCap>(&scenario);
            multisig_admin::vote(&mut cap, proposal_id, true, ts::ctx(&mut scenario));
            ts::return_shared(cap);
        };

        // 5. Execution succeeds since threshold (2) is met
        ts::next_tx(&mut scenario, SIGNER_1);
        {
            let mut cap = ts::take_shared<multisig_admin::MultiSigAdminCap>(&scenario);
            multisig_admin::execute_set_paused(&mut cap, proposal_id, true, ts::ctx(&mut scenario));
            ts::return_shared(cap);
        };

        ts::end(scenario);
    }

    #[test]
    #[expected_failure(abort_code = multisig_admin::ENotSigner)]
    fun test_multisig_vote_not_signer() {
        let mut scenario = ts::begin(SIGNER_1);
        
        // 1. Create and share MultiSig
        ts::next_tx(&mut scenario, SIGNER_1);
        {
            let mut signers = vector::empty<address>();
            vector::push_back(&mut signers, SIGNER_1);
            vector::push_back(&mut signers, SIGNER_2);
            multisig_admin::create_and_share_multisig(signers, 2, ts::ctx(&mut scenario));
        };

        // 2. Propose
        ts::next_tx(&mut scenario, SIGNER_1);
        let proposal_id;
        {
            let mut cap = ts::take_shared<multisig_admin::MultiSigAdminCap>(&scenario);
            let action = multisig_admin::action_set_paused(true);
            proposal_id = multisig_admin::propose(&mut cap, action, ts::ctx(&mut scenario));
            ts::return_shared(cap);
        };

        // 3. Non-signer tries to vote
        ts::next_tx(&mut scenario, NON_SIGNER);
        {
            let mut cap = ts::take_shared<multisig_admin::MultiSigAdminCap>(&scenario);
            // This aborts
            multisig_admin::vote(&mut cap, proposal_id, true, ts::ctx(&mut scenario));
            ts::return_shared(cap);
        };

        ts::end(scenario);
    }
}
