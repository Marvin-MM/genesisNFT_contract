# Frontend Integration Guide (nft_app)

This document provides a guide for frontend developers (React/TypeScript, dAppKit, or the Sui TS SDK) on how to natively interact with the `nft_app` smart contract package.

## 1. General Principles
- **Transactions**: Most actions require building a `Transaction` using the modern `@mysten/sui/transactions` package.
- **Sui Kiosk**: All NFTs in this platform natively use Sui Kiosk.
  - If a user doesn't have a Kiosk, you must create one for them in the same transaction using `kiosk::new`, issue the `KioskOwnerCap` to their address, and use the new Kiosk for minting.
  - Operations like trading, renting, or staking require a valid `Kiosk` and its matching `KioskOwnerCap`.

---

## 2. Reading Contract State

To build your UI, query the shared objects instantiated by the contract:

### Global Mint Configuration
Object Type: `<PACKAGE_ID>::mint::MintConfig`
- `current_phase`: Current phase. `0 = UI Closed, 1 = Allowlist, 2 = Public`.
- `mint_fee`: The standard price to mint in MIST (1 SUI = 1,000,000,000 MIST).
- `allowlist_merkle_root`: Byte array. Use this to verify your local merkle tree against the chain if driving allowlists via static files.
- `max_supply` vs `minted_count`: Use to render an `X / Y Minted` progress bar.

### Staking Pool
Object Type: `<PACKAGE_ID>::staking::StakingPool`
- `active`: Boolean. If false, disable the "Stake" button.
- `reward_rate_per_epoch`: Base tokens earned per epoch.
- `total_staked`: Total NFTs locked in the pool.

---

## 3. Core Write Transactions

### A. Standard Public Mint
**Contract**: `mint::mint_to_kiosk`

```typescript
import { Transaction } from '@mysten/sui/transactions';
import { getFullnodeUrl, SuiClient } from '@mysten/sui/client';

const tx = new Transaction();

// 1. Split exact fee from gas
const [feeCoin] = tx.splitCoins(tx.gas, [tx.pure.u64(mintFeeMist)]);

// 2. Call mint
tx.moveCall({
  target: `${PACKAGE_ID}::mint::mint_to_kiosk`,
  arguments: [
    tx.object(MINT_CONFIG_ID),
    tx.object(USER_KIOSK_ID),
    tx.object(USER_KIOSK_CAP_ID),
    tx.object(TRANSFER_POLICY_ID), // From Royalty module
    tx.pure.vector('u8', []),      // Empty array for public mint
    feeCoin,
  ],
});
```

### B. Allowlist Mint & Merkle Proofs
Generate a Merkle proof in your backend or frontend static file for the user's address. 
**Crucial Hashing Standard**: The on-chain `allowlist.move` strictly uses **Keccak256** and **sorted pairs** (identical to the OpenZeppelin MerkleTree library standard in Solidity). Ensure your off-chain generator sorts the hash pairs before hashing the nodes, otherwise, proofs will fail on-chain.

Pass the sibling hashes as `vector<vector<u8>>` to the `mint_to_kiosk` call in place of the empty array.

---

## 4. Advanced Minting Flows

### A. Commit & Reveal (Randomized Traits)
This process requires two separate transactions.
1. **Commit Tx**: Call `commit_reveal::request_mint`. The user pays the mint fee and receives a `MintCommitment` object.
2. **Reveal Tx**: Once the `MintCommitment` is finalized on-chain and its ID is captured:

```typescript
tx.moveCall({
  target: `${PACKAGE_ID}::commit_reveal::reveal`,
  arguments: [
    tx.object(COMMIT_REVEAL_CONFIG_ID),
    tx.object(MINT_CONFIG_ID),
    tx.object(MINT_COMMITMENT_ID), // Output from step 1
    tx.object(USER_KIOSK_ID),
    tx.object(USER_KIOSK_CAP_ID),
    tx.object(TRANSFER_POLICY_ID),
    tx.object('0x8'),              // Native sui::random::Random object
  ],
});
```

### B. Dutch Auction
Read `dutch_auction::current_price` to fetch the decaying price. **Note**: This function determines price linearly based on `tx_context::epoch(ctx)`, not `Clock`. Since epoch advances roughly every 24 hours on mainnet, price drops are daily steps rather than millisecond smooth. 
Call `dutch_auction::mint_via_auction` to purchase.

---

## 5. Engaging with Mechanics

### Staking NFTs safely with Extension Checks
Before a user can stake, their Kiosk must have the `StakingExtension` installed. **You must verify if it is already installed before calling `install_extension`**. Attempting to add an extension that already exists will cause a transaction abort, crashing the user experience.

1. **Check for Extension**: Query the Kiosk's dynamic fields using `suiClient.getDynamicFields` for the Kiosk ID, filtering by the `ExtensionKey<StakingExtension>` type.
2. **Build Transaction**: Conditionally inject `install_extension` if missing.

```typescript
if (!isExtensionInstalled) {
  tx.moveCall({
    target: `${PACKAGE_ID}::staking::install_extension`, 
    arguments: [tx.object(USER_KIOSK_ID), tx.object(USER_KIOSK_CAP_ID)]
  });
}

tx.moveCall({
  target: `${PACKAGE_ID}::staking::stake`,
  arguments: [
    tx.object(STAKING_POOL_ID),
    tx.object(USER_KIOSK_ID),
    tx.object(USER_KIOSK_CAP_ID),
    tx.pure.id(NFT_ID_TO_STAKE),
  ],
});
```

### Burn-to-Upgrade
User burns NFT "A" to level up the specific trait of target NFT "B". The contract accepts separate Kiosks (and their unique Caps) for each NFT in case they are not stored in the same kiosk.

```typescript
tx.moveCall({
  target: `${PACKAGE_ID}::upgrade::upgrade_nft`,
  arguments: [
    tx.object(UPGRADE_CONFIG_ID),
    tx.object(BURN_KIOSK_ID),         // Kiosk holding NFT A
    tx.object(BURN_KIOSK_CAP_ID),     // Cap for NFT A's Kiosk
    tx.pure.id(BURN_NFT_ID),          // The sacrifice
    tx.object(TARGET_KIOSK_ID),       // Kiosk holding NFT B
    tx.object(TARGET_KIOSK_CAP_ID),   // Cap for NFT B's Kiosk
    tx.pure.id(TARGET_NFT_ID),        // The NFT receiving the buff
  ],
});
```
*(If both NFTs share the same Kiosk, just pass the exact same Kiosk/Cap arguments twice).*

---

## 6. Events Indexing & Subscriptions
All actions route explicitly through `events.move`. To create a highly responsive UI, use the WebSocket subscribe API provided by `@mysten/sui/client` to detect changes instantly.

```typescript
const client = new SuiClient({ url: getFullnodeUrl('mainnet') });

// Subscribe to NFT Staking Events
const unsubscribe = await client.subscribeEvent({
  filter: {
    MoveEventType: `${PACKAGE_ID}::events::NFTStaked`,
  },
  onMessage: (event) => {
    console.log(`NFT ${event.parsedJson.nft_id} staked by ${event.parsedJson.staker}`);
    // Update local react state...
  },
});
```

## 7. Error Handling & Gas Simulation
When building transactions, dry-run them prior to prompting the user wallet for signing.
- **`client.dryRunTransactionBlock({ transactionBlock: bytes })`**: Use this to catch contract logic errors early.
- **Handling Wallet Rejections vs On-Chain Aborts**: Wrap your wallet `signAndExecuteTransaction` payload in a `try/catch`. 
  - If the error contains `Rejected from user`, the user closed the wallet without signing (no gas is spent).
  - If the transaction executes but fails on-chain, parse the `effects.status.error` to match it against specific contract abort codes (e.g. `AbortCode: 4` in `nft_app::mint` implies an out-of-supply failure). Show targeted toast notifications based on these explicit codes.
