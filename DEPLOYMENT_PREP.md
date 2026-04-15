# Pre-Deployment Checklist & Guide

Before you deploy the `nft_app` smart contracts to Sui **Mainnet** (or even Testnet), there are a few hardcoded placeholder values that *must* be replaced in the source code. Furthermore, smart contracts on Sui often require an exact set of setup transactions immediately following deployment to initialize shared states.

Follow this checklist strictly to ensure a perfect launch.

---

## 1. Code Placeholders to Replace (Before Running `sui client publish`)

These are the hardcoded strings embedded deeply in the `init` logic. Because these create immutable objects (like CoinMetadata and NFT Display patterns), **you cannot change these later.**

### A. Global NFT Display Patterns (`sources/nft.move`)
Your `SuiNFT` uses the Sui Object Display standard. Search for these lines inside the `init` function (around line 96) and replace the URLs with your actual website and metadata routing.

**Replace:**
```move
display::add(&mut disp, string::utf8(b"project_url"), string::utf8(b"https://your-project.xyz"));
display::add(&mut disp, string::utf8(b"link"),        string::utf8(b"https://your-project.xyz/nft/{token_id}"));
```
* **`project_url`**: Your main website's landing page.
* **`link`**: The specific dynamic URL structure that a marketplace will redirect a user to when they click the NFT.

### B. Reward Token Config (`sources/reward_token.move`)
The Staking Reward Token (`NFTR`) metadata is initialized once. You must upload your token's logo to a decentralized host or an HTTPS server and replace the details.

<!-- **Replace these lines inside the `init` function (around line 51):** -->
```move
b"NFTR",                        // symbol (Replace with your token ticker: e.g. "GOLD")
b"NFT Reward Token",            // name (The long-form name of the token)
b"Earned by staking SuiNFTs in the nft_app staking pool.", // description
std::option::some(url::new_unsafe_from_bytes(
    b"https://your-project.xyz/nftr_icon.png" // Replace with your coin logo URL
)),
```

---

## 2. Security Guards & Hard Limits Review

The codebase ships with several conservative hard limits to protect against runaway fees or bad actors. Ensure these align with your tokenomics. You do not need to alter them unless your specific goals exceed these constraints.

- **`MAX_ROYALTY_BPS` (`royalty.move` & `mint.move`)**: Set to **5000 (50%)**. Any attempt to set royalties higher will abort.
- **`MAX_MINT_FEE` (`mint.move`)**: Set to **10,000 SUI**.
- **`MAX_SPLIT_RECIPIENTS` (`royalty.move`)**: Set to **10**. Revenue splitting costs extra gas. To prevent DoS attacks, you cannot add more than 10 addresses to the royalty split store.
- **`MAX_PLATFORM_FEE_BPS` (`rental.move`)**: Set to **2000 (20%)**. The max fee the admin can extract from P2P rentals.

---

## 3. Post-Publish Setup Routine

When you run `sui client publish`, the `init` functions execute automatically. **However, your platform is not live yet.** You must run a specific sequence of PTBs (Programmable Transaction Blocks) to wire the modules together.

**Hold onto the outputs from the publish transaction:**
- You will receive an `AdminCap` inside your deploying wallet (`nft_app::mint::AdminCap`).
- You will receive a `RewardMintCap` inside your wallet (`nft_app::reward_token::RewardMintCap`).
- A `Publisher` object will be created and given to you.

### Step-by-Step Initialization Command (Unified PTB)

Best practice in Sui is to execute all configurations within a **single Programmable Transaction Block (PTB)** to ensure atomicity—either all configurations succeed, or none do. This prevents disjointed broken states.

To follow along in the terminal, first export the objects generated directly from your standard `sui client publish` output:
```bash
export PACKAGE_ID="0xYourPackageID"
export PUBLISHER_ID="0xYourPublisherObjectID"
export MINT_CAP="0xYourRewardMintCapID"
```

### PTB Step 1: Core Foundation
Run this to create your Collection and Royalty configurations. This command spawns the `AdminCap` which you will need for Step 2!

```bash
sui client ptb \
  --assign publisher @$PUBLISHER_ID \
  \
  --move-call $PACKAGE_ID::mint::new_collection '"My NFT Collection"' 10000u64 1000000000u64 500u16 \
  \
  --move-call $PACKAGE_ID::royalty::setup_policy publisher 500u16 0u64 \
  \
  --gas-budget 50000000
```
*Look at the output of this block and find the newly created `nft_app::mint::AdminCap`. Export it!*

### PTB Step 2: Protocol Ecosystem
Now that the `AdminCap` exists, export it alongside your MultiSig wallet signers:

```bash
export ADMIN_CAP="0xYourAdminCapID"
# Replace these with real wallet addresses!
export SIGNER_1="@0xYourActualWalletAddress1"
export SIGNER_2="@0xYourActualWalletAddress2"
```

Run the ecosystem wiring block:
```bash
sui client ptb \
  --assign admin_cap @$ADMIN_CAP \
  --assign publisher @$PUBLISHER_ID \
  --assign mint_cap @$MINT_CAP \
  \
  --move-call $PACKAGE_ID::staking::setup_pool admin_cap 100u64 \
  \
  --move-call $PACKAGE_ID::reward_vault::init_vault admin_cap mint_cap 1000000000000u64 \
  \
  --move-call $PACKAGE_ID::marketplace::setup_marketplace admin_cap 250u16 30u64 \
  \
  --move-call $PACKAGE_ID::rental::setup_renting admin_cap publisher 100000000u64 500u16 \
  \
  --move-call $PACKAGE_ID::multisig_admin::create_and_share_multisig "vector[$SIGNER_1, $SIGNER_2]" 2u64 \
  \
  --gas-budget 100000000
```
*Result*: Everything is spawned and connected correctly resulting in Shared configurations for your Minting Protocol, Royalty Splitter, Active Staking Pool with an Autonomous Reward Vault, Marketplace, Rental Protocol, and an active `MultiSigAdminCap`.

### Step 3: Upgrade & Merging Rules
The final foundational feature requires a manual call because its argument (`vector<UpgradeRule>`) is a custom object type struct which the `sui client ptb` parser restricts. We execute it via standard `call`:

```bash
sui client ptb \
  --assign admin_cap @$ADMIN_CAP \
  \
  --move-call 0x1::vector::empty "<$PACKAGE_ID::upgrade::UpgradeRule>" \
  --assign empty_rules \
  \
  --move-call $PACKAGE_ID::upgrade::create_config admin_cap empty_rules 0u8 '"Merged"' \
  \
  --gas-budget 50000000
```

---

## 4. Optional / Separate Setup Routines

Some complex setups are better managed through scripts or standalone configurations depending on the timing of your launch.

### Dutch Auction / Whitelists (`dutch_auction::create_auction`)
Auctions have short lifespans and unique targeting parameters. Run this whenever you are ready:
```bash
export COLLECTION_ID="0xYourCollectionID" # Derived from the PTB step!

sui client call --package $PACKAGE_ID --module dutch_auction --function create_auction \
  --args $ADMIN_CAP $COLLECTION_ID 2000000000 500000000 5 100 \
  --gas-budget 50000000
```

### Commit/Reveal Meta Variables (Generates `VITE_COMMIT_REVEAL_CONFIG_ID`)
Because `commit_reveal::create_config` requires passing a highly nested 3D array (`vector<vector<vector<u8>>>`), the cleanest way to execute this via terminal is by defining your traits as strict JSON strings first.

```bash
# 1. Define the variables as strict JSON strings
# Notice the single quotes outside, double quotes inside.
export TRAIT_KEYS='["Background", "Weapon"]'
export TRAIT_POOL='[["Red", "Blue"], ["Sword", "Axe"]]'
export REVEAL_DELAY=1

# 2. Execute the call
sui client call --package $PACKAGE_ID --module commit_reveal --function create_config \
  --args $ADMIN_CAP $COLLECTION_ID "$TRAIT_POOL" "$TRAIT_KEYS" $REVEAL_DELAY \
  --gas-budget 50000000
```

### Royalty Splits (`royalty::set_royalty_split`)
If you have a multi-developer team and standard percentages you plan to maintain over time, add this directly to the PTB step above, or run loosely:
```bash
export COLLECTION_ID="0xYourCollectionID"
export POLICY_CAP="0xYourPolicyCapID"

sui client call --package $PACKAGE_ID --module royalty --function set_royalty_split \
  --args $ADMIN_CAP $POLICY_CAP $COLLECTION_ID \
  "[${SIGNER_1#@}, ${SIGNER_2#@}]" "[5000, 5000]" \
  --gas-budget 50000000
```

---

### Final Step: Security Governance Enforcement

With your protocol completely deployed, configured, and bound. **Your final responsibility** for deploying completely decentralized architectures is to shift raw power. The `AdminCap` gives immediate bypass over security timelocks. 

If this contract operates under full decentralization, you must lock or burn the raw `AdminCap` and only use the `MultiSigAdminCap` for proposing parameters using delayed timelocks globally.
