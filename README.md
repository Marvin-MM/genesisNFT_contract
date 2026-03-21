# NFT App

A highly extensible, production-grade Sui Move NFT smart contract supporting dynamic traits, advanced minting mechanics, on-chain storage, rich trading mechanisms, utility mechanics, and royalty splitting.

## Architecture & Modules

The project is structured efficiently into independent modules, utilizing `public(package)` scoping for internal interactions, while leaning heavily on Sui's `TransferPolicy` and natively secured `Kiosk` features for trading and composability without regressions.

### Core Modules
* **`nft.move`**: The core structural file defining the `SuiNFT` object (`key + store`), alongside fundamental setup primitives, administrative setters (for storage updates), and destruction logic.
* **`mint.move`**: The system's central nervous system. Manages the `MintConfig`, minting limits, multi-phase states (like Allowlist versus Public), Treasury distributions, and standard direct-to-kiosk minting methods.
* **`events.move`**: Houses every structural event utilized by the system ensuring tracking consistency for off-chain indexers and explorers.
* **`traits.move`**: Handles dynamic fields-based key/value traits on the NFT. Supports "official" traits updatable exclusively via administrative scopes, and customizable consumer-owned metadata fields.

### Trading & Royalty Mechanics
* **`royalty.move`**: Sets up the strict enforcement rules via Sui's `TransferPolicy`. Ensures sellers cannot bypass the author's royalties. Implements advanced splits across up to 10 recipients atomically at the point of sale by using a shared `RoyaltySplitStore`.
* **`rental.move`**: Offers a native, time-bound rental architecture. Owners can list an NFT out for fixed intervals enforcing an expiration metric via `tx_context::epoch`. Borrowers receive a non-transferable `RentalAccessToken` usable to prove temporary possession while the NFT moves safely to an Escrow Protected Kiosk without resetting policies or risking unauthorized sales.

### Specialized Minting Flows
* **`commit_reveal.move`**: Uses Sui's `sui::random::Random` oracle to establish verifiable fairness in randomly generated trait outcomes in a two-phase commit-and-reveal transaction flow.
* **`dutch_auction.move`**: Replaces static pricing with dynamic, time-decay-based mint paths, creating completely independent auction objects that trace the pricing curve asynchronously.
* **`allowlist.move`**: Enables strict OpenZeppelin-like Merkle-Tree verification logic seamlessly embedded within the allowlist phases without ballooning on-chain state vectors.

### Mechanics & Staking
* **`upgrade.move`**: The inventory utility contract. Powers "Burn-to-Upgrade" interactions (improving official traits by sacrificing lesser tokens natively) alongside multi-token "Merging" workflows using preconfigured strategies.
* **`staking.move` & `reward_token.move`**: Uses `sui::kiosk_extension` mechanics to formally stake `SuiNFT` natively. Instead of standard locking, it injects the assets deep into isolated `Bag` extension structures making them totally impenetrable to marketplace algorithms. Outputs `REWARD_TOKEN` directly according to active staking epochs lazily upon claim.

### Storage Layers
* **`on_chain_storage.move`**: Supercharges basic image strings by appending heavily chunked native SVG metadata dynamics or natively pointing dynamically-linked IDs towards an explicit `Walrus` node instance.

## Best Practices

This system employs several robust development standards designed exclusively around the Move on Sui patterns:
* Strict numeric guards surrounding values like Platform Fees and `10,000` base distributions using mathematically shielded `u128` operations to evade truncation overflow bugs.
* Security layers restricting dangerous transactions purely behind `AdminCap`.
* Strict reliance on `sui::kiosk` primitive methods ensuring NFTs maintain their `key + store` properties throughout their entire lifespan without introducing unnecessary proxying objects or risking third-party extraction vectors.

## Getting Started 

Ensure you have the Sui binary installed and synced to testnet/mainnet parameters.

```bash
# Build the project
sui move build

# Run all rigorous test suites 
sui move test
```
