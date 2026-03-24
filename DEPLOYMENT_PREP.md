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

### Step-by-Step Initialization Commands

You can execute these initialization steps directly from your terminal using the Sui CLI (`sui client call`). Alternatively, you can write a short TypeScript script using `@mysten/sui`.

To follow along in the terminal, first export your newly created Package ID:
```bash
export PACKAGE_ID="0xYourPackageID"
export ADMIN_CAP="0xYourAdminCapID"
```

1. **Create the Collection (`mint::new_collection`)**:
   Pass a name (string), your desired maximum supply (u64), the mint fee in MIST (u64), and a starting Royalty BPS (u16).
   ```bash
   sui client call --package $PACKAGE_ID --module mint --function new_collection \
     --args "My NFT Collection" 10000 1000000000 500 \
     --gas-budget 50000000
   ```
   *Result*: Spawns the central `MintConfig` shared object.

2. **Setup the Royalty Transfer Policy (`royalty::setup_policy`)**:
   Required before any trading or split logic can occur. It defines the base royalty constraint for the Sui network. Pass your `Publisher` object ID (from the initial publish transaction), the royalty amount in BPS (e.g., 500 for 5%), and a hard minimum mist fee (e.g., 0).
   ```bash
   export PUBLISHER_ID="0xYourPublisherObjectID"

   sui client call --package $PACKAGE_ID --module royalty --function setup_policy \
     --args $PUBLISHER_ID 500 0 \
     --gas-budget 50000000
   ```
   *Result*: Spawns a Shared `TransferPolicy` and an Owned `TransferPolicyCap`.

3. **Configure Multi-Wallet Royalties (`royalty::set_royalty_split`)** *(Optional but Recommended)*:
   If you have a team, call this using the `AdminCap`, the `TransferPolicyCap` (from Step 2), and the new Collection ID (from Step 1). Pass an array of your team's Wallet addresses and an array of their shares (summing exactly to 10000).
   ```bash
   export POLICY_CAP="0xYourPolicyCapID"
   export COLLECTION_ID="0xYourCollectionID"

   sui client call --package $PACKAGE_ID --module royalty --function set_royalty_split \
     --args $ADMIN_CAP $POLICY_CAP $COLLECTION_ID \
     "[0xAddress1, 0xAddress2]" "[5000, 5000]" \
     --gas-budget 50000000
   ```

4. **Setup the Staking Pool (`staking::setup_pool`)**:
   Pass your `AdminCap` and define the exact `reward_rate_per_epoch` (e.g., 100 NFTR per epoch).
   ```bash
   sui client call --package $PACKAGE_ID --module staking --function setup_pool \
     --args $ADMIN_CAP 100 \
     --gas-budget 50000000
   ```
   *Result*: Spawns the `StakingPool` shared object.

5. **Setup the Kiosk Upgrade Config (`upgrade::create_config`)**:
   Pass the `AdminCap`, an empty vector `[]` (if you want to add `UpgradeRule` definitions later), the merge strategy number (0), and the `Merged` string.
   ```bash
   sui client call --package $PACKAGE_ID --module upgrade --function create_config \
     --args $ADMIN_CAP "[]" 0 "Merged" \
     --gas-budget 50000000
   ```
   *Result*: Spawns the `UpgradeConfig` shared object.

### Final Step: Wallet Ownership
If you intend on launching the smart contract to function truly autonomously, or if you are running it through a multisig (like Snowflake), transfer the `AdminCap` to your multisig address so that individual developers cannot manipulate the core platform maliciously.
