use opus::types::ekubo::PoolKey;
use opus::types::{ReferencePool, ReferencePoolState};
use starknet::ContractAddress;

#[starknet::interface]
pub trait INativeAdapter<TContractState> {
    // getters
    fn get_ekubo_oracle(self: @TContractState) -> ContractAddress;
    fn get_reference_pool(self: @TContractState, asset: ContractAddress) -> ReferencePool;
    fn get_reference_pool_state(self: @TContractState, asset: ContractAddress) -> ReferencePoolState;
    // setters
    fn set_reference_pool(ref self: TContractState, asset: ContractAddress, pool_key: PoolKey, minimum_liquidity: u128);
}

// Class adapter for Native yangs: assets priced by Ekubo alone (no off-chain feed), screened by
// a reference pool check (sustained liquidity + venue agreement).
// Pricing is the pessimistic median of the raw prices the standalone `ekubo` oracle reports, read
// by address; the reference pool is read directly from Ekubo Core and MUST NOT be a pool the
// oracle extension draws from, so that the check is structurally independent of the priced venue.
// The oracle token itself has no reference pool to check: arbitrage across its quote pools (the
// pricing venues) is assumed, and the guard bounds every move.
#[starknet::contract]
pub mod native_adapter {
    use access_control::access_control_component;
    use core::cmp::min;
    use core::integer::u512;
    use core::num::traits::{WideMul, Zero};
    use opus::external::ekubo::ekubo::SPOT_TWAP_DURATION;
    use opus::external::ekubo::{IEkuboOracleDispatcher, IEkuboOracleDispatcherTrait};
    use opus::external::interfaces::{IEkuboCoreDispatcher, IEkuboCoreDispatcherTrait};
    use opus::external::roles::native_adapter_roles;
    use opus::interfaces::IClassAdapter::IClassAdapter;
    use opus::interfaces::IERC20::{IERC20Dispatcher, IERC20DispatcherTrait};
    use opus::types::ekubo::{PoolKey, PoolPrice};
    use opus::types::{
        AssetInfo, BoundDirective, ClassAdapterPrice, RawPrices, ReferencePool, ReferencePoolState, TokenPair,
    };
    use opus::utils::ekubo_oracle_adapter::{IEkuboOracleAdapterDispatcher, IEkuboOracleAdapterDispatcherTrait};
    use opus::utils::math::{checked_convert_ekubo_oracle_price_to_wad, deviation_exceeds, x128_to_ray};
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess, StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_block_timestamp};
    use wadray::{RAY_PERCENT, Ray, WAD_DECIMALS, WAD_ONE, Wad};
    use super::INativeAdapter;

    //
    // Constants
    //
    // The reference pool check's parameters are contract constants by design: retuning them
    // means deploying a NativeAdapter and re-pointing the Seer's class adapter (the intended
    // knob — adapters are swappable), not governance-twiddling live state.
    //

    // Source-agreement tolerance (ray) between the priced venue (oracle extension spot price)
    // and the independent reference pool spot, on top of the reference pool's fee — the Native
    // counterpart of the Independent adapter's epsilon, hardcoded by design
    pub const EPSILON: u128 = 5 * RAY_PERCENT;

    // K_b in the design doc: consecutive periodic live observations required before the
    // reference pool's liveness counts as sustained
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
        ekubo_oracle: IEkuboOracleDispatcher,
        // Ekubo Core, for reference-pool liquidity and spot price reads
        core: IEkuboCoreDispatcher,
        // The oracle token used by Ekubo, and which does not need a reference pool
        oracle_token: ContractAddress,
        // The oracle token's decimals, read from the token once at construction; every other asset's
        // come from its reference pool
        oracle_token_decimals: u8,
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
        self.access_control.initializer(admin, Option::Some(native_adapter_roles::ADMIN));

        assert(core.is_non_zero(), 'NAT: Zero core');
        assert(ekubo_oracle.is_non_zero(), 'NAT: Zero ekubo oracle');
        assert(oracle_token.is_non_zero(), 'NAT: Zero oracle token');

        // A token's decimals are fixed at its deployment, so they are read once here; at most 18,
        // as for every token the oracle stack prices in wad
        let oracle_token_decimals: u8 = IERC20Dispatcher { contract_address: oracle_token }.decimals();
        assert(oracle_token_decimals <= WAD_DECIMALS, 'NAT: Too many decimals');

        self.core.write(IEkuboCoreDispatcher { contract_address: core });
        self.ekubo_oracle.write(IEkuboOracleDispatcher { contract_address: ekubo_oracle });
        self.oracle_token.write(oracle_token);
        self.oracle_token_decimals.write(oracle_token_decimals);
    }

    //
    // External NativeAdapter functions
    //

    #[abi(embed_v0)]
    impl INativeAdapterImpl of INativeAdapter<ContractState> {
        fn get_ekubo_oracle(self: @ContractState) -> ContractAddress {
            self.ekubo_oracle.read().contract_address
        }

        fn get_reference_pool(self: @ContractState, asset: ContractAddress) -> ReferencePool {
            self.reference_pool.read(asset)
        }

        fn get_reference_pool_state(self: @ContractState, asset: ContractAddress) -> ReferencePoolState {
            self.reference_pool_state.read(asset)
        }

        fn set_reference_pool(
            ref self: ContractState, asset: ContractAddress, pool_key: PoolKey, minimum_liquidity: u128,
        ) {
            self.access_control.assert_has_role(native_adapter_roles::SET_REFERENCE_POOL);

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
            // already clear the configured minimum, which is set at the value of the token
            // team's own full-range position in the pool (`reference_pool_check`)
            let core: IEkuboCoreDispatcher = self.core.read();
            let liquidity: u128 = core.get_pool_liquidity(pool_key);
            assert(liquidity >= minimum_liquidity, 'NAT: Liquidity below minimum');
            assert(core.get_pool_price(pool_key).sqrt_ratio.is_non_zero(), 'NAT: Zero pool price');

            // A token's decimals are fixed at its deployment, so they are read once here; at
            // most 18, as for every token the oracle stack prices in wad
            let token0_decimals: u8 = IERC20Dispatcher { contract_address: pool_key.token0 }.decimals();
            let token1_decimals: u8 = IERC20Dispatcher { contract_address: pool_key.token1 }.decimals();
            assert(token0_decimals <= WAD_DECIMALS && token1_decimals <= WAD_DECIMALS, 'NAT: Too many decimals');

            let reference_pool: ReferencePool = ReferencePool {
                pool_key, minimum_liquidity, token0_decimals, token1_decimals,
            };

            // Every update prices the asset and its agreement leg in one call with the other Native assets, and
            // the call reverts for a price the extension cannot read, aborting the update for every yang. A price
            // read as zero leaves the asset unpriced, or its agreement leg divergent at every update. Both fail
            // here instead.
            //
            // The liquidity of the counterpart's oracle pool is deliberately unchecked here: it is addressed at
            // onboarding by verifying that the reference pool's other token has an oracle pool with liquidity.
            // The extension composes the agreement leg through that pool, and Ekubo Core keeps an empty pool's
            // last tick, which anyone can move for free, so a leg composed through an empty pool would decide the
            // check. This probe cannot tell an empty oracle pool from a live one, and a non-zero liquidity check
            // would pass dust.
            //
            // The liquidity of the asset's own oracle pool is unchecked for the same reason, and it prices the
            // asset: it is verified at listing that it holds liquidity sized against the yang's `yang_asset_max`
            // (`reference_pool_check`).
            let pair: TokenPair = agreement_pair(asset, reference_pool);
            let (raw_prices, pair_prices): (Span<RawPrices>, Span<Wad>) = self
                .ekubo_oracle
                .read()
                .fetch_raw_prices_and_pair_prices(
                    array![AssetInfo { address: asset, decimals: pair.asset_decimals }].span(),
                    array![pair].span(),
                    SPOT_TWAP_DURATION,
                );
            assert(pessimistic_price(*raw_prices.at(0)).is_ok(), 'NAT: Pricing leg unavailable');
            assert((*pair_prices.at(0)).is_non_zero(), 'NAT: Agreement leg unavailable');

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
    // Batch pricing types
    //

    // An asset with a pessimistic price that still awaits its reference pool check
    #[derive(Copy, Drop)]
    struct ReferencePoolCheck {
        asset: ContractAddress,
        price: Wad,
        reference_pool: ReferencePool,
    }

    // Each asset's configuration in this adapter: unknown (not priced), the oracle token (no
    // reference pool to check), or an asset with a reference pool
    #[derive(Copy, Drop)]
    enum AssetConfiguration {
        Unknown,
        OracleToken,
        ReferencePool: ReferencePool,
    }

    //
    // External oracle functions
    //

    #[abi(embed_v0)]
    impl IClassAdapterImpl of IClassAdapter<ContractState> {
        fn get_name(self: @ContractState) -> felt252 {
            'Native'
        }

        fn fetch(ref self: ContractState, assets: Span<ContractAddress>) -> Span<Result<ClassAdapterPrice, felt252>> {
            // Only the Seer can call this function, so liveness observations are taken only by price
            // updates. Anyone can still send an update and choose its moment; `reference_pool_check`
            // explains how that is contained
            self.access_control.assert_has_role(native_adapter_roles::FETCH);

            let ekubo_oracle: IEkuboOracleDispatcher = self.ekubo_oracle.read();
            let oracle_token: ContractAddress = self.oracle_token.read();

            // First pass: each asset's configuration, read before pricing so that its cached decimals
            // price it without a token call. An unknown asset is the Seer's cue to skip (loop-safe, not a
            // panic) and is not priced. The oracle token has no reference pool to check: arbitrage
            // across its quote pools (the pricing venues) is assumed
            let mut configurations: Array<AssetConfiguration> = Default::default();
            let mut priced_assets: Array<AssetInfo> = Default::default();
            let mut pairs: Array<TokenPair> = Default::default();
            for asset in assets {
                let asset: ContractAddress = *asset;
                let configuration: AssetConfiguration = if asset == oracle_token {
                    priced_assets.append(AssetInfo { address: asset, decimals: self.oracle_token_decimals.read() });
                    AssetConfiguration::OracleToken
                } else {
                    let reference_pool: ReferencePool = self.reference_pool.read(asset);
                    if reference_pool.pool_key.token0.is_zero() {
                        AssetConfiguration::Unknown
                    } else {
                        let pair: TokenPair = agreement_pair(asset, reference_pool);
                        priced_assets.append(AssetInfo { address: asset, decimals: pair.asset_decimals });
                        pairs.append(pair);
                        AssetConfiguration::ReferencePool(reference_pool)
                    }
                };
                configurations.append(configuration);
            }

            // The raw prices and the agreement legs' extension prices, in one call. An asset without a usable price
            // still has its extension price read, which keeps the two spans aligned
            let (mut raw_prices, mut pair_prices): (Span<RawPrices>, Span<Wad>) = if priced_assets.is_empty() {
                (array![].span(), array![].span())
            } else {
                ekubo_oracle.fetch_raw_prices_and_pair_prices(priced_assets.span(), pairs.span(), SPOT_TWAP_DURATION)
            };

            // Second pass, in input order: an asset without a usable price fails on its own, and each
            // reference pool check reads and writes its asset's state in turn
            let ekubo_core: IEkuboCoreDispatcher = self.core.read();
            let now_ts: u64 = get_block_timestamp();
            let mut configurations: Span<AssetConfiguration> = configurations.span();
            let mut results: Array<Result<ClassAdapterPrice, felt252>> = Default::default();
            for asset in assets {
                let asset: ContractAddress = *asset;
                let result: Result<ClassAdapterPrice, felt252> = match *configurations.pop_front().unwrap() {
                    AssetConfiguration::Unknown => Result::Err('NAT: Unknown asset'),
                    AssetConfiguration::OracleToken => {
                        let asset_raw_prices: RawPrices = *raw_prices.pop_front().unwrap();
                        match pessimistic_price(asset_raw_prices) {
                            Result::Ok(price) => Result::Ok(
                                ClassAdapterPrice {
                                    price, twap: asset_raw_prices.twap, directive: BoundDirective::DownAccelerated,
                                },
                            ),
                            Result::Err(error) => Result::Err(error),
                        }
                    },
                    AssetConfiguration::ReferencePool(reference_pool) => {
                        let extension_price: Wad = *pair_prices.pop_front().unwrap();
                        let asset_raw_prices: RawPrices = *raw_prices.pop_front().unwrap();
                        match pessimistic_price(asset_raw_prices) {
                            Result::Ok(price) => {
                                let pending: ReferencePoolCheck = ReferencePoolCheck { asset, price, reference_pool };
                                let (price, directive): (Wad, BoundDirective) = self
                                    .reference_pool_check(ekubo_core, pending, extension_price, now_ts);

                                Result::Ok(ClassAdapterPrice { price, twap: asset_raw_prices.twap, directive })
                            },
                            Result::Err(error) => Result::Err(error),
                        }
                    },
                };
                results.append(result);
            }
            results.span()
        }
    }

    //
    // Internal functions
    //

    #[generate_trait]
    impl NativeAdapterInternalFunctions of NativeAdapterInternalFunctionsTrait {
        // The reference pool check of one priced asset, given its agreement-leg extension price: (1) the
        // periodic live-market observation, (2) agreement with the reference pool, then the
        // degraded-mode edges and the state write.
        //
        // Both reads are taken at the instant of the update, and anyone can send an update, so its
        // sender can move the reference pool around it. The guard and the configuration contain this:
        // - A forced divergence (`UpFrozen`) lasts only until the next update in the same interval whose
        //   read agrees: the guard bounds that update's candidate from the state the frozen price was
        //   bounded from (`price_guard_component::bound`). `execute_task` takes no frequency check, so
        //   keepers can always follow the forced update.
        // - A divergence held for a whole interval pauses the acceleration instead of resetting it, and
        //   only three such intervals in a row end it (`DISPUTED_CLAMPS_ENDING_ACCELERATION`).
        // - The sender cannot change a liveness observation: `minimum_liquidity` is set at the value of
        //   the token team's own full-range position in the pool, which is in range at every price, so
        //   the pool reads live while that position stands. Liquidity added and removed around an update
        //   leaves the reading live, and a swap cannot force it below the minimum (stated at the
        //   live-market observation below).
        // - A forced agreement (`DownAccelerated`) moves the price only toward the candidate, the lower of
        //   the oracle pool's 60s and 6h readings, and the guard still bounds every step.
        //
        // What a forced agreement can still do is accepted, not overlooked:
        // - A rise must be carried by both windows, and that carry is its only cost. It is set by the depth
        //   of the asset's oracle pool: the extension averages ticks, so a brief extreme price moves the 6h
        //   mean, and a pool of a few dollars carries one for a few dollars. Forced update after forced
        //   update then walks the price up, each step to the guard's ceiling, and while the pool is carried
        //   an honest update holds the price instead of lowering it: its read diverges, and its candidate
        //   is the carried one. The asset's oracle pool is assumed to hold liquidity sized against the
        //   yang's `yang_asset_max`, so that walking the price up to the guard's ceiling costs more than
        //   the debt it could back. The assumption is not checked here: it is addressed at onboarding and
        //   kept by monitoring, as for the counterpart's oracle pool in `set_reference_pool`, and
        //   `ReferencePriceDiverged` reports every honest update that disagrees with a carried price.
        // - A fall needs the 60s window alone. A dip of that window, forced to agree, takes one down step
        //   per stored price, each final for its interval, and it accelerates once the 6h window has
        //   fallen a down step below the guard's trailing average, where a genuine fall of more than a
        //   down step leaves it until that average follows. Any bound that stopped the dip would hold a
        //   genuine fall back as well, and collateral value is inflated for the period that the bounded
        //   price takes to catch up to the true price (`price_guard_component::bound_from`).
        fn reference_pool_check(
            ref self: ContractState,
            ekubo_core: IEkuboCoreDispatcher,
            pending: ReferencePoolCheck,
            extension_price: Wad,
            now_ts: u64,
        ) -> (Wad, BoundDirective) {
            let ReferencePoolCheck { asset, price, reference_pool }: ReferencePoolCheck = pending;
            let pool_key: PoolKey = reference_pool.pool_key;

            // (1) live-market observation, taken at most once per OBS_PERIOD: only liquidity clearing the
            // configured minimum counts. The minimum is set at the value of the token team's own
            // full-range position in the pool, which is in range at every price, so every observation
            // reads live while that position stands: liquidity that the sender of an update adds and
            // removes around it cannot change the reading, and a swap cannot force it below the minimum
            let mut state: ReferencePoolState = self.reference_pool_state.read(asset);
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

            // Arbitrage closes a gap between the venues only once it exceeds the reference pool's
            // fee, so the pool sits up to its fee away from the market with no one to correct it:
            // the tolerance is EPSILON on top of the fee. No separate zero check is needed: a zero
            // price on either side is 100% away from the other, beyond the tolerance. The extension
            // price is zero when the pair has no data; the reference price is zero when its pool is
            // uninitialized or drained, or its price is too large to convert
            let tolerance: Ray = EPSILON.into() + x128_to_ray(pool_key.fee);
            let agree: bool = !deviation_exceeds(extension_price, reference_price, tolerance);
            if !agree {
                self.emit(ReferencePriceDiverged { asset, extension_price, reference_price });
            }

            let reference_pool_check_passed: bool = sustained && agree;
            // degraded-mode transition edges (state.was_degraded = previous reference pool check outcome)
            if !reference_pool_check_passed && !state.was_degraded {
                self.emit(DegradedModeEntered { asset });
            } else if reference_pool_check_passed && state.was_degraded {
                self.emit(DegradedModeExited { asset });
            }

            state.was_degraded = !reference_pool_check_passed;
            self.reference_pool_state.write(asset, state);

            let directive: BoundDirective = if reference_pool_check_passed {
                BoundDirective::DownAccelerated
            } else {
                BoundDirective::UpFrozen
            };
            (price, directive)
        }

        // Spot price of `asset` in the reference pool's other token, in Wad.
        // Ekubo Core's `sqrt_ratio` is sqrt(token1/token0) in raw units as a Q64.128-style
        // value (< 2^192); squaring and shifting right by 128 yields the x128 raw ratio the
        // shared converter expects, scaled by the token decimals cached at configuration.
        // Returns 0 for an uninitialized pool, a zero intermediate, or a magnitude no Wad may hold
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
                checked_convert_ekubo_oracle_price_to_wad(price_x128, token0_decimals, token1_decimals)
                    .unwrap_or(Zero::zero())
            } else {
                // the pool price is asset-per-token0; convert it to the wad price of token0
                // denominated in `asset` (normal orientation), then invert into asset-per-quote
                let quote_in_asset: Wad = checked_convert_ekubo_oracle_price_to_wad(
                    price_x128, token0_decimals, token1_decimals,
                )
                    .unwrap_or(Zero::zero());
                if quote_in_asset.is_zero() {
                    return Zero::zero();
                }
                WAD_ONE.into() / quote_in_asset
            }
        }
    }

    // The pessimistic median: the lower of an asset's spot price and TWAP — the pessimistic of two
    // venue-consensus prices, mirroring the Pragma min(spot, TWAP) construction. A zero one means at
    // least two quotes of one window are missing: no usable price
    fn pessimistic_price(raw_prices: RawPrices) -> Result<Wad, felt252> {
        let price: Wad = min(raw_prices.spot, raw_prices.twap);
        if price.is_zero() {
            Result::Err('NAT: No usable price')
        } else {
            Result::Ok(price)
        }
    }

    // The agreement leg's query: `asset` in the reference pool's other token, with both decimals
    // from the reference-pool config
    fn agreement_pair(asset: ContractAddress, reference_pool: ReferencePool) -> TokenPair {
        let pool_key: PoolKey = reference_pool.pool_key;
        if pool_key.token0 == asset {
            TokenPair {
                asset,
                asset_decimals: reference_pool.token0_decimals,
                counterpart: pool_key.token1,
                counterpart_decimals: reference_pool.token1_decimals,
            }
        } else {
            TokenPair {
                asset,
                asset_decimals: reference_pool.token1_decimals,
                counterpart: pool_key.token0,
                counterpart_decimals: reference_pool.token0_decimals,
            }
        }
    }
}
