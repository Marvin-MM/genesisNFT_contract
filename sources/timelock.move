module nft_app::timelock {


    // ── Error Codes ───────────────────────────────────────────────────────────

    const ENotReady: u64 = 0;
    const ENoPendingChange: u64 = 1;

    // ── Structs ───────────────────────────────────────────────────────────────

    /// A struct that enforces a time delay before applying parameter updates.
    /// `T` must have `store` and `copy` (e.g. u64, u16, bool, address).
    public struct TimeLockConfig<T: store + copy + drop> has store {
        /// The active parameter value
        current_value: T,
        /// The proposed new value awaiting the time lock
        pending_value: option::Option<T>,
        /// The epoch when the proposal was made
        pending_epoch: u64,
        /// Minimum epochs that must pass before execution
        min_lock_epochs: u64,
    }

    // ── Functions ─────────────────────────────────────────────────────────────

    /// Create a new time-locked parameter.
    public fun new<T: store + copy + drop>(initial_value: T, min_lock_epochs: u64): TimeLockConfig<T> {
        TimeLockConfig {
            current_value: initial_value,
            pending_value: option::none(),
            pending_epoch: 0,
            min_lock_epochs,
        }
    }

    /// Propose a change to the parameter. Overwrites any existing pending change.
    public fun propose_change<T: store + copy + drop>(config: &mut TimeLockConfig<T>, new_value: T, ctx: &TxContext) {
        config.pending_value = option::some(new_value);
        config.pending_epoch = tx_context::epoch(ctx);
    }

    /// Complete the proposal and apply the change if the lock period has passed.
    /// Returns the new active value.
    public fun execute_change<T: store + copy + drop>(config: &mut TimeLockConfig<T>, ctx: &TxContext): T {
        assert!(option::is_some(&config.pending_value), ENoPendingChange);
        let current_epoch = tx_context::epoch(ctx);
        assert!(current_epoch >= config.pending_epoch + config.min_lock_epochs, ENotReady);

        let new_val = option::extract(&mut config.pending_value);
        config.current_value = new_val;
        config.pending_epoch = 0;
        
        new_val
    }

    /// Cancel an active proposal.
    public fun cancel_change<T: store + copy + drop>(config: &mut TimeLockConfig<T>) {
        config.pending_value = option::none();
        config.pending_epoch = 0;
    }

    // ── Accessors ─────────────────────────────────────────────────────────────

    public fun current_value<T: store + copy + drop>(config: &TimeLockConfig<T>): T {
        config.current_value
    }

    public fun has_pending<T: store + copy + drop>(config: &TimeLockConfig<T>): bool {
        option::is_some(&config.pending_value)
    }

    public fun get_pending<T: store + copy + drop>(config: &TimeLockConfig<T>): option::Option<T> {
        config.pending_value
    }
}
