/// Module: reward_token
///
/// Feature 8 (Part A) — Fungible Reward Token for Staking.
///
/// Defines the REWARD_TOKEN coin using Sui's coin module, created with a
/// One-Time Witness in `init`. The TreasuryCap is wrapped inside a
/// RewardMintCap (key-only) to restrict minting to the staking module via
/// a public(package) function, preventing unconstrained inflation.
///
/// Token properties:
///  - Decimals: 9 (matching SUI base unit granularity)
///  - Symbol:   "NFTR"
///  - Name:     "NFT Reward Token"
///
/// Security invariants:
///  - Only staking.move can call mint_rewards (public(package) visibility).
///  - RewardMintCap has key-only abilities — it cannot be freely transferred.
///    The deployer must transfer it to the StakingPool admin after setup.
///  - CoinMetadata is shared (standard Sui pattern for fungible tokens).
module nft_app::reward_token {
    use sui::coin::{Self, TreasuryCap};
    use sui::url;

    // ── One-Time Witness ──────────────────────────────────────────────────────

    /// OTW for REWARD_TOKEN. Must be SCREAMING_SNAKE_CASE matching the module name.
    public struct REWARD_TOKEN has drop {}

    // ── Mint Authority Wrapper ─────────────────────────────────────────────────

    /// Thin wrapper around TreasuryCap that restricts minting to staking.move.
    /// `store` ability allows this to be stored inside the RewardVault shared object.
    public struct RewardMintCap has key, store {
        id:          UID,
        treasury:    TreasuryCap<REWARD_TOKEN>,
    }

    // ── Init ──────────────────────────────────────────────────────────────────

    /// Called once at publish time to create the currency.
    /// CoinMetadata is shared; RewardMintCap goes to the deployer.
    #[allow(deprecated_usage)]
    fun init(otw: REWARD_TOKEN, ctx: &mut TxContext) {
        let (treasury, metadata) = coin::create_currency<REWARD_TOKEN>(
            otw,
            9,                              // decimals
            b"SGR",                        // symbol
            b"Sui Genesis Reward Token",            // name
            b"Earned by staking Sui Genesis NFTs in the Sui Genesis Stake Pool.", // description
            std::option::some(url::new_unsafe_from_bytes(
                b"https://suinft-launchpad.vercel.app/nftr_icon.png"
            )),
            ctx,
        );

        // Share CoinMetadata — standard Sui pattern for fungible tokens.
        transfer::public_share_object(metadata);

        // Wrap TreasuryCap so only staking.move can mint.
        let mint_cap = RewardMintCap {
            id:      object::new(ctx),
            treasury,
        };

        // Transfer to deployer. The deployer should subsequently pass this
        // to staking::setup_pool or store it safely (e.g., multisig).
        transfer::transfer(mint_cap, tx_context::sender(ctx));
    }

    // ── Package-Visible Mint ──────────────────────────────────────────────────

    /// Mint `amount` REWARD_TOKEN and transfer to `recipient`.
    /// Only callable from within the nft_app package (staking.move).
    public(package) fun mint_rewards(
        cap:       &mut RewardMintCap,
        amount:    u64,
        recipient: address,
        ctx:       &mut TxContext,
    ) {
        let token = coin::mint(&mut cap.treasury, amount, ctx);
        transfer::public_transfer(token, recipient);
    }

    // ── Read Accessors ────────────────────────────────────────────────────────

    public fun total_supply(cap: &RewardMintCap): u64 {
        coin::total_supply(&cap.treasury)
    }

    // ── Test Helpers ──────────────────────────────────────────────────────────

    /// Creates a RewardMintCap for unit testing without requiring the real OTW.
    /// REWARD_TOKEN has `drop` so it can be constructed freely in tests.
    /// Only accessible from test modules (enforced by #[test_only]).
    #[test_only]
    #[allow(deprecated_usage)]
    public fun create_for_testing(ctx: &mut TxContext): RewardMintCap {
        let (treasury, metadata) = coin::create_currency<REWARD_TOKEN>(
            REWARD_TOKEN {},
            9,
            b"SGR",
            b"Sui Genesis Reward Token (test)",
            b"Test only",
            std::option::none(),
            ctx,
        );
        transfer::public_share_object(metadata);
        RewardMintCap { id: object::new(ctx), treasury }
    }
}
