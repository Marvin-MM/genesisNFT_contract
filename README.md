# Sui NFT Application (nft_app)

A comprehensive, production-grade NFT platform and smart contract library built on the Sui blockchain. It uses the Sui **Kiosk** standard natively and comes fully featured with advanced minting mechanisms, dynamic metadata, embedded royalty splits, rental protocols, and DeFi integrations (staking).

## Architecture Overview

The `nft_app` consists of specialized, interconnected modules that manage the lifecycle of the `SuiNFT` object:

### Core Modules

* **`nft.move`**: Defines the foundational `SuiNFT` object. Enforces the `key + store` abilities required for Sui Kiosk compatibility and handles standard metadata (name, description, image_url).
* **`mint.move`**: Controls the minting lifecycle. Uses a shared `MintConfig` object to govern total supply, mint phases, treasury revenue collection, and per-wallet global mint limits. Gatekeeps creation through an `AdminCap`.
* **`royalty.move`**: Enforces secondary market creator earnings. Configures a custom `TransferPolicy` attached to the NFT. Integrates an optional `RoyaltySplitStore` to automatically fan-out sales revenue to up to 10 split recipients in a single transaction.
* **`traits.move`**: Manages extensible metadata attributes. Traits are stored as dynamic fields on the NFT object. Defines "official" traits (modifiable only by admins or internal package systems) and user-assigned traits.
* **`events.move`**: The central registry of all emitted events (Mints, Upgrades, Phase changes, Staking activity) facilitating easy indexing and state-tracking for dApps.

### Native Utility Modules

* **`rental.move`**: A decentralized time-rental protocol. Lenders list their NFTs for an epoch-based price; borrowers pay to receive a soulbound `RentalAccessToken` (a proof-of-borrow) while the NFT stays locked in a protected Kiosk.

### Advanced Features & Extended Mechanics

1. **Two-Phase Commit-Reveal (`commit_reveal.move`)**
   Supports verifiable random trait generation. Users buy a soulbound `MintCommitment` first, then reveal it in a subsequent transaction leveraging Sui's native on-chain `sui::random::Random` oracle to prevent exploitation.

2. **Dutch Auction Minting (`dutch_auction.move`)**
   Spawns independent dynamic auction objects with linear price decay, routing funds directly to the central treasury.

3. **Merkle Allowlists (`allowlist.move`)**
   Highly efficient, OpenZeppelin-compatible off-chain allowlist tracking. Validates Keccak256 sorted-pair merkle proofs passed from the frontend to allow tiered mint phases without state bloat.

4. **On-Chain Storage (`on_chain_storage.move`)**
   Extends NFT image capabilities beyond basic URLs. Supports dynamic field injection of full on-chain SVG bytes or decentralized Walrus Protocol blob references.

5. **Burn-to-Upgrade & Merging (`upgrade.move`)**
   Enables players or collectors to sacrifice ("burn") NFTs to physically increment the core stats/traits of a target NFT. Alternatively, allows exactly fusing two distinct NFTs into an entirely new creation utilizing varied trait reconciliation strategies.

6. **Staking & Yield (`staking.move` & `reward_token.move`)**
   A non-custodial staking primitive using the `sui::kiosk_extension` standard. Users can stake their NFTs safely within their own Kiosk's isolated extension bag, earning granular fractional `REWARD_TOKEN`s (NFTR) per epoch over time without risking listing vulnerabilities.

---

## Technical Security & Principles

* All assets are minted directly into the user's **Kiosk** via `mint_to_kiosk`, securing secondary market revenue from the moment of creation.
* Robust cross-module authentication relies on standard `public(package)` scoping for trusted internal updates. `kiosk::lock` and isolated extension `bag::add` commands prevent unsanctioned asset withdrawals.
* Errors and Edge limits (Maximum Royalty BPS, Split Limits, Maximum Platform Rental Fees) are aggressively guarded to protect user capital.

## Getting Started

Deploying to Localnet or Testnet:

```bash
# Verify the build
sui move build

# Run unit and integration tests
sui move test

# Publish
sui client publish --gas-budget 100000000
```
