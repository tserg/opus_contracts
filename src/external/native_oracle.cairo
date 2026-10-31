use opus::types::LivenessState;
use opus::types::ekubo::PoolKey;
use starknet::ContractAddress;

#[starknet::interface]
pub trait INativeOracle<TContractState> {
    // getters
    fn get_liveness(self: @TContractState, asset: ContractAddress) -> LivenessState;
    fn get_oracle_token(self: @TContractState) -> ContractAddress;
    fn get_reference_pool(self: @TContractState, asset: ContractAddress) -> PoolKey;
    // setters
    fn set_ekubo_oracle(ref self: TContractState, ekubo_oracle: ContractAddress);
    fn set_reference_pool(ref self: TContractState, asset: ContractAddress, pool: PoolKey);
}

// Class adapter for Native yangs: assets priced by Ekubo alone (no off-chain feed), gated by
// a reference-pool live-market check (just-in-time liquidity detection + venue agreement).
// Pricing comes from the standalone pessimistic `ekubo` oracle by address; the reference
// pool is read directly from Ekubo Core and MUST NOT be a pool the oracle extension draws
// from, so that the check is structurally independent of the priced venue.
#[starknet::contract]
pub mod native_oracle {
    use access_control::access_control_component;
    use core::cmp::min;
    use core::integer::u512;
    use core::num::traits::{WideMul, Zero};
    use opus::external::interfaces::{IEkuboCoreDispatcher, IEkuboCoreDispatcherTrait};
    use opus::external::roles::native_oracle_roles;
    use opus::interfaces::IClassOracle::IClassOracle;
    use opus::interfaces::IERC20::{IERC20Dispatcher, IERC20DispatcherTrait};
    use opus::interfaces::IEkuboReferencePool::{IEkuboReferencePoolDispatcher, IEkuboReferencePoolDispatcherTrait};
    use opus::interfaces::IOracle::{IOracleDispatcher, IOracleDispatcherTrait};
    use opus::types::ekubo::{PoolKey, PoolPrice};
    use opus::types::{BoundDirective, LivenessState, QuoteTokenInfo};
    use opus::utils::ekubo_oracle_adapter::ekubo_oracle_adapter_component::SPOT_TWAP_DURATION;
    use opus::utils::ekubo_oracle_adapter::{IEkuboOracleAdapterDispatcher, IEkuboOracleAdapterDispatcherTrait};
    use opus::utils::math::{convert_ekubo_oracle_price_to_wad, deviation_exceeds};
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess, StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_block_timestamp};
    use wadray::{RAY_PERCENT, WAD_ONE, Wad};
    use super::INativeOracle;

    //
    // Constants
    //
    // Gate parameters are contract constants by design: retuning them means deploying a new
    // NativeOracle and re-pointing the Seer's class adapter (the intended knob — adapters are
    // swappable), not governance-twiddling live state.
    //

    // Agreement tolerance between the priced venue (oracle extension spot leg) and the
    // independent reference pool spot (ray)
    pub const DELTA_POOL: u128 = 3 * RAY_PERCENT;
    // K_b in the design doc: consecutive gated live observations required before the
    // live-market check counts as sustained (BoundDownDoubling)
    pub const REQUIRED_LIVE_OBS: u8 = 4;
    // Seconds between gated liveness observations;
    // REQUIRED_LIVE_OBS x OBS_PERIOD = 24h = half the guard's minimum memory (96 intervals = 2d)
    pub const OBS_PERIOD: u64 = 6 * 60 * 60;
    // For the oracle token itself (which has no reference pool — its quote pools are the
    // venues), the minimum number of live quote pools for the liveness observation to pass
    pub const MIN_LIVE_ORACLE_POOLS: u32 = 2;

    //
    // Components
    //

    component!(path: access_control_component, storage: access_control, event: AccessControlEvent);

    #[abi(embed_v0)]
    impl AccessControlPublic = access_control_component::AccessControl<ContractState>;
    impl AccessControlHelpers = access_control_component::AccessControlHelpers<ContractState>;

    //
    // Storage
    //

    #[storage]
    struct Storage {
        // components
        #[substorage(v0)]
        access_control: access_control_component::Storage,
        // the standalone pessimistic Ekubo oracle: pricing via fetch_price
        ekubo_oracle: IOracleDispatcher,
        // same address as `ekubo_oracle`: get_leg / get_legs views
        ekubo_legs: IEkuboReferencePoolDispatcher,
        // Ekubo Core, for reference-pool liquidity and spot price reads
        core: IEkuboCoreDispatcher,
        // the oracle extension's oracle token (EKUBO); constructor-fixed, NO setter —
        // its quote pools are the venues, so it needs no reference-pool config
        oracle_token: ContractAddress,
        // canonical tick_spacing of the extension's oracle pools, for reconstructing
        // the quote-pool keys of the oracle token; constructor-set
        oracle_pool_tick_spacing: u128,
        // (asset) -> (reference PoolKey) — a pool NOT drawn on by the oracle extension
        reference_pool: Map<ContractAddress, PoolKey>,
        // (asset) -> (packed liveness state)
        liveness: Map<ContractAddress, LivenessState>,
    }

    //
    // Events
    //

    #[event]
    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub enum Event {
        AccessControlEvent: access_control_component::Event,
        DegradedModeEntered: DegradedModeEntered,
        DegradedModeExited: DegradedModeExited,
        EkuboOracleUpdated: EkuboOracleUpdated,
        LivenessBreached: LivenessBreached,
        ReferenceDiverged: ReferenceDiverged,
        ReferencePoolUpdated: ReferencePoolUpdated,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct DegradedModeEntered {
        #[key]
        pub asset: ContractAddress,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct DegradedModeExited {
        #[key]
        pub asset: ContractAddress,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct EkuboOracleUpdated {
        pub old: ContractAddress,
        pub new: ContractAddress,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct LivenessBreached {
        #[key]
        pub asset: ContractAddress,
        // zeroed PoolKey for the oracle token (its liveness is over the quote pools)
        pub pool: PoolKey,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct ReferenceDiverged {
        #[key]
        pub asset: ContractAddress,
        pub deviation: Wad,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct ReferencePoolUpdated {
        pub asset: ContractAddress,
        pub pool: PoolKey,
    }

    //
    // Constructor
    //

    #[constructor]
    fn constructor(
        ref self: ContractState,
        admin: ContractAddress,
        core: ContractAddress,
        ekubo_oracle: ContractAddress,
        oracle_token: ContractAddress,
        oracle_pool_tick_spacing: u128,
    ) {
        self.access_control.initializer(admin, Option::Some(native_oracle_roles::ADMIN));

        assert(core.is_non_zero(), 'NAT: Zero core');
        assert(ekubo_oracle.is_non_zero(), 'NAT: Zero ekubo oracle');
        assert(oracle_token.is_non_zero(), 'NAT: Zero oracle token');
        assert(oracle_pool_tick_spacing.is_non_zero(), 'NAT: Zero tick spacing');

        self.core.write(IEkuboCoreDispatcher { contract_address: core });
        self.ekubo_oracle.write(IOracleDispatcher { contract_address: ekubo_oracle });
        self.ekubo_legs.write(IEkuboReferencePoolDispatcher { contract_address: ekubo_oracle });
        self.oracle_token.write(oracle_token);
        self.oracle_pool_tick_spacing.write(oracle_pool_tick_spacing);

        self.emit(EkuboOracleUpdated { old: Zero::zero(), new: ekubo_oracle });
    }

    //
    // External NativeOracle functions
    //

    #[abi(embed_v0)]
    impl INativeOracleImpl of INativeOracle<ContractState> {
        fn get_liveness(self: @ContractState, asset: ContractAddress) -> LivenessState {
            self.liveness.read(asset)
        }

        fn get_oracle_token(self: @ContractState) -> ContractAddress {
            self.oracle_token.read()
        }

        fn get_reference_pool(self: @ContractState, asset: ContractAddress) -> PoolKey {
            self.reference_pool.read(asset)
        }

        fn set_ekubo_oracle(ref self: ContractState, ekubo_oracle: ContractAddress) {
            self.access_control.assert_has_role(native_oracle_roles::SET_EKUBO_ORACLE);
            assert(ekubo_oracle.is_non_zero(), 'NAT: Zero ekubo oracle');

            let old: ContractAddress = self.ekubo_oracle.read().contract_address;
            self.ekubo_oracle.write(IOracleDispatcher { contract_address: ekubo_oracle });
            self.ekubo_legs.write(IEkuboReferencePoolDispatcher { contract_address: ekubo_oracle });

            self.emit(EkuboOracleUpdated { old, new: ekubo_oracle });
        }

        fn set_reference_pool(ref self: ContractState, asset: ContractAddress, pool: PoolKey) {
            self.access_control.assert_has_role(native_oracle_roles::SET_REFERENCE_POOL);

            // the oracle token needs no config: its quote pools are the venues
            assert(asset != self.oracle_token.read(), 'NAT: Oracle token');
            assert(pool.token0 == asset || pool.token1 == asset, 'NAT: Pool missing asset');
            let other_token: ContractAddress = if pool.token0 == asset {
                pool.token1
            } else {
                pool.token0
            };
            assert(other_token.is_non_zero(), 'NAT: Zero pool token');

            // Distinctness invariant: the reference pool must not be a pool the oracle
            // extension draws on, or the live-market check would be measuring the very
            // venue it is supposed to cross-examine (the structural uniBTC clause)
            let oracle_extension: ContractAddress = IEkuboOracleAdapterDispatcher {
                contract_address: self.ekubo_oracle.read().contract_address,
            }
                .get_oracle_extension();
            assert(pool.extension != oracle_extension, 'NAT: Pool is oracle pool');

            self.reference_pool.write(asset, pool);

            self.emit(ReferencePoolUpdated { asset, pool });
        }
    }

    //
    // External class oracle functions
    //

    #[abi(embed_v0)]
    impl IClassOracleImpl of IClassOracle<ContractState> {
        fn get_name(self: @ContractState) -> felt252 {
            'Native'
        }

        fn fetch(ref self: ContractState, asset: ContractAddress) -> Result<(Wad, BoundDirective), felt252> {
            let is_oracle_token: bool = asset == self.oracle_token.read();
            let pool: PoolKey = self.reference_pool.read(asset);
            if !is_oracle_token && pool.token0.is_zero() {
                // loop-safe: an unknown asset is the Seer's cue to skip, not a panic
                return Result::Err('NAT: Unknown asset');
            }

            // pricing: propagate the pessimistic oracle's error unchanged ('EKB: ...')
            let price: Wad = self.ekubo_oracle.read().fetch_price(asset)?;

            // (1) live-market observation — time-gated, at most one state write per OBS_PERIOD;
            // reading liquidity just-in-time at gated updates makes add-liquidity/observe/remove
            // round trips cost the attacker the full period per observation
            let mut state: LivenessState = self.liveness.read(asset);
            let now_ts: u64 = get_block_timestamp();
            if now_ts >= state.last_obs_ts + OBS_PERIOD {
                let live: bool = if is_oracle_token {
                    self.oracle_token_pools_live(asset)
                } else {
                    self.core.read().get_pool_liquidity(pool).is_non_zero()
                };
                if !live {
                    let event_pool: PoolKey = if is_oracle_token {
                        zero_pool_key()
                    } else {
                        pool
                    };
                    self.emit(LivenessBreached { asset, pool: event_pool });
                }
                state.consecutive_live = if live {
                    min(state.consecutive_live + 1, REQUIRED_LIVE_OBS)
                } else {
                    0
                };
                state.last_obs_ts = now_ts;
            }
            let sustained: bool = state.consecutive_live >= REQUIRED_LIVE_OBS;

            // (2) agreement — evaluated fresh every call (no strike state)
            let agree: bool = if is_oracle_token {
                self.oracle_token_legs_agree(asset)
            } else {
                let reference_price: Wad = self.reference_pool_spot_wad(pool, asset);
                if reference_price.is_zero() {
                    return Result::Err('NAT: Invalid pool price');
                }
                let quote_token: ContractAddress = if pool.token0 == asset {
                    pool.token1
                } else {
                    pool.token0
                };
                let ext_leg: Wad = self.ekubo_legs.read().get_leg(asset, quote_token, SPOT_TWAP_DURATION);
                let legs_agree: bool = ext_leg.is_non_zero()
                    && !deviation_exceeds(ext_leg, reference_price, DELTA_POOL.into());
                if !legs_agree {
                    let deviation: Wad = if ext_leg > reference_price {
                        ext_leg - reference_price
                    } else {
                        reference_price - ext_leg
                    };
                    self.emit(ReferenceDiverged { asset, deviation });
                }
                legs_agree
            };

            let gate_ok: bool = sustained && agree;
            // degraded-mode transition edges (state.was_degraded = previous gate outcome)
            if !gate_ok && !state.was_degraded {
                self.emit(DegradedModeEntered { asset });
            }
            if gate_ok && state.was_degraded {
                self.emit(DegradedModeExited { asset });
            }
            state.was_degraded = !gate_ok;
            // single packed write combining the gated observation and the edge flag
            self.liveness.write(asset, state);

            let directive: BoundDirective = if gate_ok {
                BoundDirective::DownDoubling
            } else {
                BoundDirective::UpFrozen
            };
            Result::Ok((price, directive))
        }
    }

    //
    // Internal functions
    //

    fn zero_pool_key() -> PoolKey {
        PoolKey { token0: Zero::zero(), token1: Zero::zero(), fee: 0, tick_spacing: 0, extension: Zero::zero() }
    }

    #[generate_trait]
    impl NativeOracleInternalFunctions of NativeOracleInternalFunctionsTrait {
        // Reconstructs the canonical key of an oracle-extension quote pool:
        // tokens sorted ascending, zero fee, the canonical oracle tick spacing,
        // and the oracle extension itself as the pool extension
        fn canonical_pool_key(self: @ContractState, base: ContractAddress, quote: ContractAddress) -> PoolKey {
            let base_val: u256 = Into::<ContractAddress, felt252>::into(base).into();
            let quote_val: u256 = Into::<ContractAddress, felt252>::into(quote).into();
            let (token0, token1) = if base_val < quote_val {
                (base, quote)
            } else {
                (quote, base)
            };
            let oracle_extension: ContractAddress = IEkuboOracleAdapterDispatcher {
                contract_address: self.ekubo_oracle.read().contract_address,
            }
                .get_oracle_extension();
            PoolKey {
                token0, token1, fee: 0, tick_spacing: self.oracle_pool_tick_spacing.read(), extension: oracle_extension,
            }
        }

        // Liveness for the oracle token itself: at least MIN_LIVE_ORACLE_POOLS of its
        // quote pools (the pricing venues) must hold liquidity
        fn oracle_token_pools_live(self: @ContractState, asset: ContractAddress) -> bool {
            let core: IEkuboCoreDispatcher = self.core.read();
            let quote_tokens: Span<QuoteTokenInfo> = IEkuboOracleAdapterDispatcher {
                contract_address: self.ekubo_oracle.read().contract_address,
            }
                .get_quote_tokens();

            let mut live_count: u32 = 0;
            for info in quote_tokens {
                let pool_key: PoolKey = self.canonical_pool_key(asset, *info.address);
                if core.get_pool_liquidity(pool_key).is_non_zero() {
                    live_count += 1;
                }
            }
            live_count >= MIN_LIVE_ORACLE_POOLS
        }

        // Agreement for the oracle token: at least two non-zero spot legs, all pairwise
        // within DELTA_POOL of one another
        fn oracle_token_legs_agree(self: @ContractState, asset: ContractAddress) -> bool {
            let mut legs: Span<Wad> = self.ekubo_legs.read().get_legs(asset, SPOT_TWAP_DURATION);
            let mut nonzero: Array<Wad> = Default::default();
            for leg in legs {
                if (*leg).is_non_zero() {
                    nonzero.append(*leg);
                }
            }
            if nonzero.len() < 2 {
                return false;
            }

            let nonzero: Span<Wad> = nonzero.span();
            let mut agree: bool = true;
            let mut i: u32 = 0;
            while i < nonzero.len() {
                let mut j: u32 = i + 1;
                while j < nonzero.len() {
                    if deviation_exceeds(*nonzero.at(i), *nonzero.at(j), DELTA_POOL.into()) {
                        agree = false;
                    }
                    j += 1;
                }
                i += 1;
            }
            agree
        }

        // Spot price of `asset` in the reference pool's other token, in Wad.
        // Ekubo Core's `sqrt_ratio` is sqrt(token1/token0) in raw units as a Q64.128-style
        // value (< 2^192); squaring and shifting right by 128 yields the x128 raw ratio the
        // shared converter expects. Returns 0 for an uninitialized pool or a zero intermediate.
        fn reference_pool_spot_wad(self: @ContractState, pool: PoolKey, asset: ContractAddress) -> Wad {
            let pool_price: PoolPrice = self.core.read().get_pool_price(pool);
            if pool_price.sqrt_ratio.is_zero() {
                return Zero::zero();
            }

            // squared is < 2^384, so limb3 is provably zero; dropping limb0 shifts right by 128
            let wide: u512 = pool_price.sqrt_ratio.wide_mul(pool_price.sqrt_ratio);
            let price_x128: u256 = u256 { low: wide.limb1, high: wide.limb2 };

            let token0_decimals: u8 = IERC20Dispatcher { contract_address: pool.token0 }.decimals();
            let token1_decimals: u8 = IERC20Dispatcher { contract_address: pool.token1 }.decimals();

            if asset == pool.token0 {
                convert_ekubo_oracle_price_to_wad(price_x128, token0_decimals, token1_decimals)
            } else {
                // the pool price is asset-per-token0; convert it to the wad price of token0
                // denominated in `asset` (normal orientation), then invert into asset-per-quote
                let quote_in_asset: Wad = convert_ekubo_oracle_price_to_wad(
                    price_x128, token0_decimals, token1_decimals,
                );
                if quote_in_asset.is_zero() {
                    return Zero::zero();
                }
                let one: Wad = WAD_ONE.into();
                one / quote_in_asset
            }
        }
    }
}
