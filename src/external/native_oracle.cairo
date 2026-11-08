use opus::types::ekubo::PoolKey;
use opus::types::{ReferencePool, ReferencePoolState};
use starknet::ContractAddress;

#[starknet::interface]
pub trait INativeOracle<TContractState> {
    // getters
    fn get_reference_pool(self: @TContractState, asset: ContractAddress) -> ReferencePool;
    fn get_reference_pool_state(self: @TContractState, asset: ContractAddress) -> ReferencePoolState;
    // setters
    fn set_reference_pool(ref self: TContractState, asset: ContractAddress, pool_key: PoolKey, minimum_liquidity: u128);
}

// Class adapter for Native yangs: assets priced by Ekubo alone (no off-chain feed), screened by
// a reference-pool live-market check (just-in-time liquidity detection + venue agreement).
// Pricing comes from the standalone pessimistic `ekubo` oracle by address; the reference
// pool is read directly from Ekubo Core and MUST NOT be a pool the oracle extension draws
// from, so that the check is structurally independent of the priced venue. The oracle token
// itself has no reference pool and no market check: arbitrage across its quote pools (the
// pricing venues) is assumed, and the guard bounds every move.
#[starknet::contract]
pub mod native_oracle {
    use access_control::access_control_component;
    use core::cmp::min;
    use core::integer::u512;
    use core::num::traits::{WideMul, Zero};
    use opus::external::ekubo::ekubo::SPOT_TWAP_DURATION;
    use opus::external::interfaces::{IEkuboCoreDispatcher, IEkuboCoreDispatcherTrait};
    use opus::external::roles::native_oracle_roles;
    use opus::interfaces::IClassOracle::IClassOracle;
    use opus::interfaces::IERC20::{IERC20Dispatcher, IERC20DispatcherTrait};
    use opus::interfaces::IEkuboReferencePool::{IEkuboReferencePoolDispatcher, IEkuboReferencePoolDispatcherTrait};
    use opus::interfaces::IOracle::{IOracleDispatcher, IOracleDispatcherTrait};
    use opus::types::ekubo::{PoolKey, PoolPrice};
    use opus::types::{BoundDirective, ReferencePool, ReferencePoolState};
    use opus::utils::ekubo_oracle_adapter::{IEkuboOracleAdapterDispatcher, IEkuboOracleAdapterDispatcherTrait};
    use opus::utils::math::{convert_ekubo_oracle_price_to_wad, deviation_exceeds};
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess, StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_block_timestamp};
    use wadray::{RAY_PERCENT, WAD_DECIMALS, WAD_ONE, Wad};
    use super::INativeOracle;

    //
    // Constants
    //
    // Market-check parameters are contract constants by design: retuning them means deploying a
    // NativeOracle and re-pointing the Seer's class adapter (the intended knob — adapters are
    // swappable), not governance-twiddling live state.
    //

    // Source-agreement tolerance (ray) between the priced venue (oracle extension spot price)
    // and the independent reference pool spot — the Native counterpart of the Independent
    // adapter's epsilon, hardcoded by design
    pub const EPSILON: u128 = 5 * RAY_PERCENT;

    // K_b in the design doc: consecutive periodic live observations required before the
    // live-market check counts as sustained
    pub const REQUIRED_LIVE_OBS: u8 = 8;

    // Seconds between periodic liveness observations;
    // REQUIRED_LIVE_OBS x OBS_PERIOD of sustained liveness; the first observation after a pin is
    // immediate, so the earliest pass is 7 periods (42h) after pinning
    pub const OBS_PERIOD: u64 = 6 * 60 * 60;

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
        // Ekubo oracle adapter
        ekubo_oracle: IOracleDispatcher,
        // Ekubo Core, for reference-pool liquidity and spot price reads
        core: IEkuboCoreDispatcher,
        // The oracle token used by Ekubo, and which does not need a reference pool
        oracle_token: ContractAddress,
        // Mapping of each asset to its pinned reference market (pool key + minimum liquidity)
        reference_pool: Map<ContractAddress, ReferencePool>,
        // Mapping of each asset to its reference pool state
        reference_pool_state: Map<ContractAddress, ReferencePoolState>,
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
        ReferencePoolLiquidityBelowMinimum: ReferencePoolLiquidityBelowMinimum,
        ReferencePoolUpdated: ReferencePoolUpdated,
        ReferencePriceDiverged: ReferencePriceDiverged,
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
    pub struct ReferencePoolLiquidityBelowMinimum {
        #[key]
        pub asset: ContractAddress,
        pub pool_key: PoolKey,
        pub minimum_liquidity: u128,
        pub liquidity: u128,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct ReferencePoolUpdated {
        #[key]
        pub asset: ContractAddress,
        pub reference_pool: ReferencePool,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct ReferencePriceDiverged {
        #[key]
        pub asset: ContractAddress,
        pub extension_price: Wad,
        pub reference_price: Wad,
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
    ) {
        self.access_control.initializer(admin, Option::Some(native_oracle_roles::ADMIN));

        assert(core.is_non_zero(), 'NAT: Zero core');
        assert(ekubo_oracle.is_non_zero(), 'NAT: Zero ekubo oracle');
        assert(oracle_token.is_non_zero(), 'NAT: Zero oracle token');

        self.core.write(IEkuboCoreDispatcher { contract_address: core });
        self.ekubo_oracle.write(IOracleDispatcher { contract_address: ekubo_oracle });
        self.oracle_token.write(oracle_token);
    }

    //
    // External NativeOracle functions
    //

    #[abi(embed_v0)]
    impl INativeOracleImpl of INativeOracle<ContractState> {
        fn get_reference_pool(self: @ContractState, asset: ContractAddress) -> ReferencePool {
            self.reference_pool.read(asset)
        }

        fn get_reference_pool_state(self: @ContractState, asset: ContractAddress) -> ReferencePoolState {
            self.reference_pool_state.read(asset)
        }

        fn set_reference_pool(
            ref self: ContractState, asset: ContractAddress, pool_key: PoolKey, minimum_liquidity: u128,
        ) {
            self.access_control.assert_has_role(native_oracle_roles::SET_REFERENCE_POOL);

            assert(asset != self.oracle_token.read(), 'NAT: Oracle token');
            assert(pool_key.token0 == asset || pool_key.token1 == asset, 'NAT: Pool missing asset');
            assert(minimum_liquidity.is_non_zero(), 'NAT: Zero minimum liquidity');

            // Distinctness invariant: the reference pool must not be a pool the oracle
            // extension draws on
            let oracle_extension: ContractAddress = IEkuboOracleAdapterDispatcher {
                contract_address: self.ekubo_oracle.read().contract_address,
            }
                .get_oracle_extension();
            assert(pool_key.extension != oracle_extension, 'NAT: Pool is oracle pool');

            // Config-time existence probe: an unknown or mistyped PoolKey reads as zero
            // liquidity and zero price on Ekubo Core, and the standing liquidity must
            // already clear the configured minimum
            let core: IEkuboCoreDispatcher = self.core.read();
            let liquidity: u128 = core.get_pool_liquidity(pool_key);
            assert(liquidity >= minimum_liquidity, 'NAT: Liquidity below minimum');
            assert(core.get_pool_price(pool_key).sqrt_ratio.is_non_zero(), 'NAT: Zero pool price');

            // A token's decimals are fixed at its deployment, so they are read once here; at
            // most 18, as for every token the oracle stack prices in wad
            let token0_decimals: u8 = IERC20Dispatcher { contract_address: pool_key.token0 }.decimals();
            let token1_decimals: u8 = IERC20Dispatcher { contract_address: pool_key.token1 }.decimals();
            assert(token0_decimals <= WAD_DECIMALS && token1_decimals <= WAD_DECIMALS, 'NAT: Too many decimals');

            let reference_pool = ReferencePool { pool_key, minimum_liquidity, token0_decimals, token1_decimals };
            self.reference_pool.write(asset, reference_pool);

            // A swapped-in venue starts with no liveness attested: zeroing the counters blocks a
            // new pool from inheriting the previous pool's sustained-observation streak. The
            // degraded flag carries over because it tracks the asset, not the pool, which keeps
            // the DegradedModeEntered/Exited stream alternating across a re-pin
            let previous_state: ReferencePoolState = self.reference_pool_state.read(asset);
            self
                .reference_pool_state
                .write(
                    asset,
                    ReferencePoolState {
                        consecutive_live_obs: 0, last_obs_ts: 0, was_degraded: previous_state.was_degraded,
                    },
                );

            self.emit(ReferencePoolUpdated { asset, reference_pool });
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
            // Only the Seer can call this function to update liveness. An unrestricted
            // entry point would let anyone schedule the periodic observations around
            // their own liquidity
            self.access_control.assert_has_role(native_oracle_roles::FETCH);

            let ekubo_oracle: IOracleDispatcher = self.ekubo_oracle.read();

            // pricing: propagate the pessimistic oracle's error unchanged ('EKB: ...')
            let price: Wad = ekubo_oracle.fetch_price(asset)?;

            // The oracle token needs no reference pool and no market check: arbitrage across
            // its quote pools (the pricing venues) is assumed.
            if asset == self.oracle_token.read() {
                return Result::Ok((price, BoundDirective::DownAccelerated));
            }

            let reference_pool: ReferencePool = self.reference_pool.read(asset);
            let pool_key: PoolKey = reference_pool.pool_key;
            if pool_key.token0.is_zero() {
                // loop-safe: an unknown asset is the Seer's cue to skip, not a panic
                return Result::Err('NAT: Unknown asset');
            }

            // (1) live-market observation — rate-limited: at most one state write per
            // OBS_PERIOD; reading liquidity just-in-time at periodic updates makes
            // add-liquidity/observe/remove round trips cost the attacker the full period
            // per observation, and only liquidity clearing the configured minimum counts.
            let ekubo_core: IEkuboCoreDispatcher = self.core.read();
            let mut state: ReferencePoolState = self.reference_pool_state.read(asset);
            let now_ts: u64 = get_block_timestamp();
            if now_ts >= state.last_obs_ts + OBS_PERIOD {
                let liquidity: u128 = ekubo_core.get_pool_liquidity(pool_key);
                let minimum_liquidity: u128 = reference_pool.minimum_liquidity;
                let live: bool = liquidity >= minimum_liquidity;
                if !live {
                    self.emit(ReferencePoolLiquidityBelowMinimum { asset, pool_key, minimum_liquidity, liquidity });
                }
                state
                    .consecutive_live_obs =
                        if live {
                            min(state.consecutive_live_obs + 1, REQUIRED_LIVE_OBS)
                        } else {
                            0
                        };
                state.last_obs_ts = now_ts;
            }
            let sustained: bool = state.consecutive_live_obs >= REQUIRED_LIVE_OBS;

            // (2) agreement — compared fresh every call; a single divergence degrades
            // immediately (unlike liveness, which requires REQUIRED_LIVE_OBS consecutive
            // live observations to confirm)
            let reference_price: Wad = self.reference_pool_spot_wad(ekubo_core, reference_pool, asset);
            if reference_price.is_zero() {
                return Result::Err('NAT: Invalid reference price');
            }
            let (counterpart, asset_decimals, counterpart_decimals) = if pool_key.token0 == asset {
                (pool_key.token1, reference_pool.token0_decimals, reference_pool.token1_decimals)
            } else {
                (pool_key.token0, reference_pool.token1_decimals, reference_pool.token0_decimals)
            };
            let extension_price: Wad = IEkuboReferencePoolDispatcher { contract_address: ekubo_oracle.contract_address }
                .get_pair_price(asset, asset_decimals, counterpart, counterpart_decimals, SPOT_TWAP_DURATION);

            // a zero extension price (no data for the pair) deviates from any positive
            // reference by 100% of it > EPSILON, so it needs no separate zero check
            let agree: bool = !deviation_exceeds(extension_price, reference_price, EPSILON.into());
            if !agree {
                self.emit(ReferencePriceDiverged { asset, extension_price, reference_price });
            }

            let market_check_passed: bool = sustained && agree;
            // degraded-mode transition edges (state.was_degraded = previous market-check outcome)
            if !market_check_passed && !state.was_degraded {
                self.emit(DegradedModeEntered { asset });
            } else if market_check_passed && state.was_degraded {
                self.emit(DegradedModeExited { asset });
            }

            state.was_degraded = !market_check_passed;
            self.reference_pool_state.write(asset, state);

            let directive: BoundDirective = if market_check_passed {
                BoundDirective::DownAccelerated
            } else {
                BoundDirective::UpFrozen
            };
            Result::Ok((price, directive))
        }
    }

    //
    // Internal functions
    //

    #[generate_trait]
    impl NativeOracleInternalFunctions of NativeOracleInternalFunctionsTrait {
        // Spot price of `asset` in the reference pool's other token, in Wad.
        // Ekubo Core's `sqrt_ratio` is sqrt(token1/token0) in raw units as a Q64.128-style
        // value (< 2^192); squaring and shifting right by 128 yields the x128 raw ratio the
        // shared converter expects, scaled by the token decimals cached at configuration.
        // Returns 0 for an uninitialized pool or a zero intermediate.
        fn reference_pool_spot_wad(
            self: @ContractState,
            ekubo_core: IEkuboCoreDispatcher,
            reference_pool: ReferencePool,
            asset: ContractAddress,
        ) -> Wad {
            let pool: PoolKey = reference_pool.pool_key;
            let pool_price: PoolPrice = ekubo_core.get_pool_price(pool);
            if pool_price.sqrt_ratio.is_zero() {
                return Zero::zero();
            }

            // squared is < 2^384, so limb3 is provably zero; dropping limb0 shifts right by 128
            let wide: u512 = pool_price.sqrt_ratio.wide_mul(pool_price.sqrt_ratio);
            let price_x128: u256 = u256 { low: wide.limb1, high: wide.limb2 };

            let token0_decimals: u8 = reference_pool.token0_decimals;
            let token1_decimals: u8 = reference_pool.token1_decimals;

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
                WAD_ONE.into() / quote_in_asset
            }
        }
    }
}
