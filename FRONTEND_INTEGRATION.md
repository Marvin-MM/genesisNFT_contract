# Frontend Integration Guide (nft_app)

This document provides a guide for frontend developers (React/TypeScript, dAppKit, or raw Sui TS SDK) on how to interact with the `nft_app` smart contract package.

## 1. General Principles
- **Programmable Transaction Blocks (PTBs)**: Most actions require building a `TransactionBlock`. You will often chain commands together (like splitting SUI coins to pay for a mint).
- **Sui Kiosk**: All NFTs in this platform natively use Sui Kiosk.
  - If a user doesn't have a Kiosk, you must create one for them in the same transaction block using `kiosk::new`, issue the `KioskOwnerCap` to their address, and use the new Kiosk for minting.
  - Operations like trading, renting, or staking require a valid `Kiosk` and `KioskOwnerCap`.

---

## 2. Reading Contract State

To build your UI, query the shared objects instantiated by the contract:

### Global Mint Configuration
Object Type: `<PACKAGE_ID>::mint::MintConfig`
- `treasury_balance`: Check accrued funds.
- `mint_fee`: The standard price to mint in MIST (1 SUI = 1,000,000,000 MIST).
- `current_phase`: Current phase. `0 = UI Closed, 1 = Allowlist, 2 = Public`.
- `allowlist_merkle_root`: Byte array. If present, use this to verify your local merkle tree against the chain.
- `max_supply` vs `minted_count`: Use to render an `X / Y Minted` progress bar.

### Staking Pool
Object Type: `<PACKAGE_ID>::staking::StakingPool`
- `active`: Boolean. If false, disable the "Stake" button.
- `reward_rate_per_epoch`: Base tokens earned per epoch.
- `total_staked`: Total NFTs locked in the pool.

---

## 3. Core Write Transactions (PTBs)

### A. Standard Public Mint
**Contract**: `mint::mint_to_kiosk`
```typescript
import { TransactionBlock } from '@mysten/sui.js/transactions';

const txb = new TransactionBlock();
// 1. Split exact fee from gas
const [feeCoin] = txb.splitCoins(txb.gas, [txb.pure(mintFeeMist)]);

// 2. Call mint
txb.moveCall({
  target: `${PACKAGE_ID}::mint::mint_to_kiosk`,
  arguments: [
    txb.object(MINT_CONFIG_ID),
    txb.object(USER_KIOSK_ID),
    txb.object(USER_KIOSK_CAP_ID),
    txb.object(TRANSFER_POLICY_ID), // From Royalty module
    txb.pure(merkleProofBytes),     // Empty array [] if public mint
    feeCoin,
    txb.object('0x8') // The active Clock object
  ],
});
```

### B. Allowlist Mint
Generate a Merkle proof in your backend or frontend static file for the user's address. Pass the sibling hashes as `vector<vector<u8>>` to the `mint_to_kiosk` call in place of the empty array.

---

## 4. Advanced Minting Flows

### A. Commit & Reveal (Randomized Traits)
This process takes two separate user signatures/transactions, or a backend relayer.
1. **Commit Tx**: Call `commit_reveal::request_mint`. The user pays the mint fee and receives a `MintCommitment` object.
2. **Reveal Tx**: Once the `MintCommitment` is finalized on-chain, read its ID.
```typescript
txb.moveCall({
  target: `${PACKAGE_ID}::commit_reveal::reveal`,
  arguments: [
    txb.object(COMMIT_REVEAL_CONFIG_ID),
    txb.object(MINT_CONFIG_ID),
    txb.object(MINT_COMMITMENT_ID), // From step 1
    txb.object(USER_KIOSK_ID),
    txb.object(USER_KIOSK_CAP_ID),
    txb.object(TRANSFER_POLICY_ID),
    txb.object('0x8'),           // Clock object
    txb.object('0x...'),         // The system sui::random::Random object
  ],
});
```

### B. Dutch Auction
Read `dutch_auction::current_price(auctionId, clockId)` to render the precise moving price to the user in your React UI.
Call `dutch_auction::buy` to purchase.

---

## 5. Engaging with Mechanics

### Staking NFTs
Before a user can stake, their Kiosk must have the `StakingExtension` installed.

1. **Check for Extension**: Read the User's Kiosk object dynamic fields, or safely wrap an `install_extension` call if you aren't sure.
2. **Stake**:
```typescript
txb.moveCall({
  target: `${PACKAGE_ID}::staking::install_extension`, // Optional/Idempotent if handled
  arguments: [txb.object(USER_KIOSK_ID), txb.object(USER_KIOSK_CAP_ID)]
});

txb.moveCall({
  target: `${PACKAGE_ID}::staking::stake`,
  arguments: [
    txb.object(STAKING_POOL_ID),
    txb.object(USER_KIOSK_ID),
    txb.object(USER_KIOSK_CAP_ID),
    txb.pure(NFT_ID_TO_STAKE),
  ],
});
```

### Burn-to-Upgrade
User burns NFT "A" to level up the specific trait of NFT "B".
```typescript
txb.moveCall({
  target: `${PACKAGE_ID}::upgrade::upgrade_nft`,
  arguments: [
    txb.object(UPGRADE_CONFIG_ID),
    txb.object(USER_KIOSK_ID),        // Kiosk holding NFT A
    txb.object(USER_KIOSK_CAP_ID),
    txb.pure(BURN_NFT_ID),            // The sacrifice
    txb.object(USER_KIOSK_ID),        // target Kiosk
    txb.object(USER_KIOSK_CAP_ID),
    txb.pure(TARGET_NFT_ID),          // The NFT receiving the buff
  ],
});
```

## 6. Events Indexing
All actions emit events from `events.move`. Use the Sui indexer or WebSockets to listen to:
- `nft_app::events::NFTMinted`
- `nft_app::events::NFTUpgraded`
- `nft_app::events::NFTStaked`
- `nft_app::events::RewardsClaimed`
- `nft_app::events::RoyaltySplitPaid` 

These events are strictly shaped and contain the necessary metadata (`nft_id`, `recipient`, `amount`) for creating an offline graph of the contract's history.
