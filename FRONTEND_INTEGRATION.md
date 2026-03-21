# Frontend Integration Guide (Developer Docs)

This document is designed to guide frontend developers on how to properly interface with the `nft_app` smart contracts via the `sui.js` or `@mysten/sui` SDKs, specifically covering standard integration practices for our core, minting, staking, and upgrade modules.

## 1. General Architecture & Kiosks

Most integrations center around the fact that all assets natively enter and exit via a **Sui Kiosk** environment. 
- You should expect all NFTs fetched from a user's wallet to actually reside inside their initialized Kiosk (`0x2::kiosk::Kiosk`) object.
- **PTB Requirement**: Nearly all mint or trading actions require passing in `&mut Kiosk` and `&KioskOwnerCap`. Your application will need a frontend flow to query `sui_getObjectsOwnedByAddress` and find the user's `KioskOwnerCap`. If it doesn't exist, your transaction should bundle an initialization call to `0x2::kiosk::new()`.

## 2. Reading Contract State

To query global configuration objects, use the respective object IDs (supplied by the deployer) to run `sui_getObject` commands with `showContent: true`.

*   **Minting Configurations**: Read `MintConfig`. Look for `current_phase` (`0` typically means Closed, `1` Allowlist, `2` Public). Check `max_per_wallet_public` parameters.
*   **Dutch Auction Data**: Using the `AuctionConfig` ID, calculate the dynamic sale price. Because `sui_getObject` reveals the exact `start_epoch`, `start_price`, and `decay_per_epoch`, you can use Javascript `Math.max()` to simulate the precise `decay` value natively on the frontend without doing unneeded RPC calls.
*   **Staking Rate**: Query the `StakingPool` object. Extract the `reward_rate_per_epoch` from its contents to calculate potential APY for the UI.

## 3. Creating Programmable Transaction Blocks (PTB)

Below are standardized execution flows for the SDK (`TransactionBlock`/`Transaction`).

### Minting an NFT

If the user targets standard minting flows:

```javascript
import { Transaction } from "@mysten/sui/transactions";

const tx = new Transaction();
// Create split coin for payment from Gas
const [paymentCoin] = tx.splitCoins(tx.gas, [tx.pure.u64("1000000000")]); // e.g. 1 SUI

tx.moveCall({
    target: `${PACKAGE_ID}::mint::mint_to_kiosk`,
    arguments: [
        tx.object(MINT_CONFIG_ID),       // &mut MintConfig
        tx.object(USER_KIOSK_ID),        // &mut Kiosk
        tx.object(USER_KIOSK_CAP_ID),    // &KioskOwnerCap
        tx.object(POLICY_ID),            // &TransferPolicy<SuiNFT>
        paymentCoin,                     // Coin<SUI>
        tx.pure.vector('u8', []),        // merkle_proof
    ]
});
```
*Note: If the `current_phase` is strictly set to allowlists, construct the Keccak256 tree hashes dynamically on the server or UI and pass them into the `merkle_proof` array.*

### Staking an NFT

Because our staking logic uses Native Kiosk Extensions (for asset locking), your `stake` button logic must also ensure that the `StakingExtension` is actively installed on their active Kiosk:

```javascript
// Step 1: Pre-flight check off-chain via `kiosk_extension::is_installed`
// or just bundle the install call natively into the PTB!

const tx = new Transaction();
tx.moveCall({
    target: `${PACKAGE_ID}::staking::install_extension`,
    arguments: [
        tx.object(USER_KIOSK_ID), 
        tx.object(USER_KIOSK_CAP_ID)
    ]
});

// Step 2: Push the item securely into the backend Bag
tx.moveCall({
    target: `${PACKAGE_ID}::staking::stake`,
    arguments: [
        tx.object(STAKING_POOL_ID), 
        tx.object(USER_KIOSK_ID), 
        tx.object(USER_KIOSK_CAP_ID), 
        tx.pure.id(NFT_OBJECT_ID)
    ]
});
```

### Claiming Rewards & Unstaking

You can `claim_rewards` natively without pulling the NFT out. Unstaking will automatically trigger the final claim algorithm alongside it.

```javascript
const tx = new Transaction();
tx.moveCall({
    target: `${PACKAGE_ID}::staking::unstake`,
    arguments: [
        tx.object(STAKING_POOL_ID),
        tx.object(REWARD_MINT_CAP_ID),
        tx.object(USER_KIOSK_ID),
        tx.object(USER_KIOSK_CAP_ID),
        tx.object(TRANSFER_POLICY_ID),  // Requires the standard policy as a reference
        tx.pure.id(NFT_OBJECT_ID)
    ]
});
```

### Upgrading / Merging 

For `Burn-to-Upgrade`, you must instruct the user to select one NFT as the sacrifice and another as the target. The system will index the `UpgradeConfig` logic arrays.

```javascript
const tx = new Transaction();
tx.moveCall({
    target: `${PACKAGE_ID}::upgrade::upgrade_nft`,
    arguments: [
        tx.object(UPGRADE_CONFIG_ID),
        tx.object(USER_KIOSK_ID),           // Sacrifice Kiosk
        tx.object(USER_KIOSK_CAP_ID),
        tx.pure.id(SACRIFICE_NFT_ID),       // Object to Burn
        tx.object(USER_KIOSK_ID),           // Target Kiosk
        tx.object(USER_KIOSK_CAP_ID),
        tx.pure.id(TARGET_NFT_ID)           // Object to retain incremented stats
    ]
});
```

## 4. Querying Custom On-Chain Storage 

Feature 6 integrates complex storage patterns. A `SuiNFT` object contains a `storage_type: u8` field.
* `0` = Basic URL (Parse standard `image_url` string value)
* `1` = On-Chain SVG (Dynamic Field)
* `2` = Walrus Blob ID (Dynamic Field)

Since it is backed by dynamic fields to prevent massive load limits on indexers, you must run:
`sui_getDynamicFieldObject` passing the `ObjectId` of the particular NFT and the equivalent byte-array representing the key (e.g., `["s", "v", "g"]` or `["w", "a", "l", "r", "u", "s"]`). You can natively render the output on standard Web UI blobs using `<object>` strings.
