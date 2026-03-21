# nft_app — Production NFT Collection on Sui

A full-stack Sui Move NFT collection contract implementing minting fees,
enforced on-chain royalties, dynamic traits, and time-based NFT rental.

---

## Module Structure

```
nft_app/
├── Move.toml
├── sources/
│   ├── events.move    — all on-chain events (centralised)
│   ├── nft.move       — SuiNFT type, Display, OTW, burn
│   ├── mint.move      — MintConfig, AdminCap, mint_to_kiosk, treasury
│   ├── royalty.move   — TransferPolicy, royalty_rule, lock_rule
│   ├── traits.move    — dynamic trait CRUD (owner + admin)
│   └── rental.move    — ProtectedTP, RentalPolicy, access token rental
└── tests/
    └── nft_tests.move — unit + integration tests
```

---

## Architecture Overview

### Why Kiosk?

NFTs are locked inside Kiosks — shared on-chain storefronts. The `lock_rule`
in `royalty.move` prevents any NFT from being taken out of a Kiosk without
satisfying the `TransferPolicy`. This means royalties **cannot be bypassed**,
unlike Ethereum NFTs where marketplaces can ignore EIP-2981.

### Object Ownership Map

```
Publisher       → deployer address (transfer to multisig on mainnet)
PolicyCap       → deployer address (transfer to multisig on mainnet)
AdminCap        → deployer address (transfer to multisig on mainnet)
MintConfig      → shared object (everyone reads, only AdminCap mutates)
TransferPolicy  → shared object (everyone references during purchases)
RentalPolicy    → shared object (rental parameters)
ProtectedTP     → shared object (rental module's internal bypass policy)
SuiNFT          → locked inside user's Kiosk
```

---

## Deployment Steps

### 1. Publish the package

```bash
sui client publish --gas-budget 200000000
```

Save the package ID from the output:
```bash
export PACKAGE=<package_id>
```

### 2. Set up the collection

```bash
sui client call \
  --package $PACKAGE \
  --module mint \
  --function new_collection \
  --args \
    '"My NFT Collection"' \   # name
    1000 \                     # max_supply
    1000000000 \               # mint_fee in MIST (1 SUI)
    500 \                      # royalty_bps (5%)
  --gas-budget 10000000
```

Save the shared `MintConfig` ID and your `AdminCap` ID:
```bash
export MINT_CONFIG=<MintConfig object ID>
export ADMIN_CAP=<AdminCap object ID>
```

### 3. Set up the TransferPolicy (royalty enforcement)

```bash
sui client call \
  --package $PACKAGE \
  --module royalty \
  --function setup_policy \
  --args \
    $PUBLISHER \    # Publisher object from step 1
    500 \           # royalty_bps (must match step 2)
    0 \             # min_royalty_mist (0 = no floor)
  --gas-budget 10000000
```

Save the shared `TransferPolicy` ID and your `TransferPolicyCap`:
```bash
export TRANSFER_POLICY=<TransferPolicy object ID>
export POLICY_CAP=<TransferPolicyCap object ID>
```

### 4. (Optional) Set up rental

```bash
sui client call \
  --package $PACKAGE \
  --module rental \
  --function setup_renting \
  --args \
    $ADMIN_CAP \
    $PUBLISHER \
    1000000 \    # default price per epoch (0.001 SUI)
    200 \        # platform_fee_bps (2%)
  --gas-budget 10000000
```

### 5. Secure your admin objects

**For mainnet**: immediately transfer `AdminCap`, `Publisher`, and `PolicyCap`
to a multisig address:

```bash
sui client transfer \
  --object-id $ADMIN_CAP \
  --to <multisig_address> \
  --gas-budget 5000000
```

---

## Minting (User Flow)

Users need an existing Kiosk. If they don't have one:

```bash
sui client call \
  --package sui::kiosk \
  --module kiosk \
  --function new \
  --gas-budget 5000000
```

Then mint:

```bash
sui client call \
  --package $PACKAGE \
  --module mint \
  --function mint_to_kiosk \
  --args \
    $MINT_CONFIG \
    <payment_coin_id> \    # Coin<SUI> with value >= mint_fee
    <user_kiosk_id> \
    <user_kiosk_cap_id> \
    $TRANSFER_POLICY \
    '"My NFT"' \           # name
    '"A great NFT"' \      # description
    '"ipfs://Qm..."' \     # image_url
    '"ipfs://Qm..."' \     # thumbnail_url
  --gas-budget 20000000
```

---

## Buying / Selling (PTB Flow)

Purchases must be executed as a single Programmable Transaction Block (PTB)
to satisfy the `TransferPolicy` hot-potato:

```typescript
// TypeScript SDK example
const tx = new Transaction();

// 1. Purchase from seller's kiosk
const [nft, transferRequest] = tx.moveCall({
  target: `${suiKioskPkg}::kiosk::purchase`,
  arguments: [tx.object(sellerKioskId), tx.pure(nftId), tx.splitCoins(tx.gas, [salePrice])],
});

// 2. Pay royalty
const royaltyCoin = tx.splitCoins(tx.gas, [royaltyAmount]);
tx.moveCall({
  target: `${PACKAGE}::royalty::pay`,
  arguments: [tx.object(TRANSFER_POLICY), transferRequest, royaltyCoin],
});

// 3. Lock into buyer's kiosk (satisfies lock_rule)
tx.moveCall({
  target: `${suiKioskPkg}::kiosk::lock`,
  arguments: [tx.object(buyerKioskId), tx.object(buyerKioskCap), tx.object(TRANSFER_POLICY), nft],
});

// 4. Confirm TransferRequest
tx.moveCall({
  target: `${suiTransferPolicyPkg}::transfer_policy::confirm_request`,
  arguments: [tx.object(TRANSFER_POLICY), transferRequest],
});

await client.signAndExecuteTransaction({ signer, transaction: tx });
```

---

## Admin Operations

### Withdraw treasury

```bash
sui client call \
  --package $PACKAGE \
  --module mint \
  --function withdraw_treasury \
  --args $ADMIN_CAP $MINT_CONFIG \
  --gas-budget 5000000
```

### Pause minting

```bash
sui client call \
  --package $PACKAGE \
  --module mint \
  --function set_paused \
  --args $ADMIN_CAP $MINT_CONFIG true \
  --gas-budget 5000000
```

### Update royalty

```bash
sui client call \
  --package $PACKAGE \
  --module royalty \
  --function update_royalty_bps \
  --args $ADMIN_CAP $POLICY_CAP $TRANSFER_POLICY $MINT_CONFIG 750 \   # 7.5%
  --gas-budget 5000000
```

---

## Dynamic Traits

```bash
# Add a trait (owner)
sui client call \
  --package $PACKAGE \
  --module traits \
  --function add_trait \
  --args <kiosk_id> <kiosk_cap_id> <nft_id> '"rarity"' '"Legendary"' \
  --gas-budget 5000000

# Admin set official trait (e.g., XP level)
sui client call \
  --package $PACKAGE \
  --module traits \
  --function admin_set_trait \
  --args $ADMIN_CAP <kiosk_id> <nft_id> '"xp_level"' '"42"' \
  --gas-budget 5000000
```

---

## Security Checklist

- [ ] Transfer `AdminCap` to multisig before first public mint
- [ ] Transfer `Publisher` to multisig (needed for future policy updates)
- [ ] Transfer `PolicyCap` to multisig (protects royalty withdrawal)
- [ ] Verify `max_supply` is set correctly before announcing the collection
- [ ] Test the full purchase PTB on testnet before mainnet launch
- [ ] Monitor the `MintFeePaid`, `RoyaltyPaid` events via your indexer
- [ ] Set `mint_fee` to 0 only during controlled whitelist phases

---

## Key Security Properties

| Threat | Mitigation |
|---|---|
| Royalty bypass via direct transfer | `lock_rule` prevents NFT from leaving any Kiosk without policy resolution |
| Admin key compromise | Use multisig for all three cap objects |
| Infinite mint | `max_supply` enforced with strict `<` comparison, never resets |
| Overpay exploit | Excess payment returned atomically in same tx |
| Reentrance | Sui's object model makes reentrancy structurally impossible |
| Free mint during paused | `assert!(!config.paused)` is the first guard in `mint_to_kiosk` |
| Trait spamming | Per-key 64-byte / per-value 256-byte limits |
| Official trait stripping | `is_official = true` traits blocked from owner removal |
| Rental double-spend | `active_rental` option checked before new rental starts |
| Epoch manipulation | `tx_context::epoch` is consensus-level, not user-controlled |

---

## Event Index

| Event | Module | Key Fields |
|---|---|---|
| `NFTMinted` | events | nft_id, creator, fee_paid, supply_after |
| `NFTBurned` | events | nft_id, owner |
| `TraitAdded` | events | nft_id, trait_key, trait_value |
| `TraitUpdated` | events | nft_id, old_value, new_value |
| `TraitRemoved` | events | nft_id, trait_key |
| `MintFeeUpdated` | events | old_fee, new_fee |
| `CollectionPauseToggled` | events | is_paused |
| `TreasuryWithdrawn` | events | amount, recipient |
| `RoyaltyBpsUpdated` | events | old_bps, new_bps |
| `RoyaltyPaid` | events | sale_price, royalty_fee, payer |
| `NFTListedForRent` | events | nft_id, price_per_epoch |
| `NFTRented` | events | borrower, start_epoch, end_epoch |
| `NFTRentalEnded` | events | lender, borrower |
