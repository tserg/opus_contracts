use core::num::traits::{Bounded, Zero};
use opus::types::ekubo::PoolKey;
use opus::types::pragma::{AggregationMode, IndependentAssetConfig, PairSettings, PriceValidityThresholds, TwapReading};
use opus::types::{
    ConsecutiveClamps, DistributionInfo, DownAcceleratedPause, GuardParams, Health, HealthTrait, MedianOracleTokenPrice,
    Provision, ReferencePool, ReferencePoolState, Request, Trove, UpFrozenBound, YangAdapterClass, YangBalance,
    YangConfig,
};
use starknet::ContractAddress;
use starknet::storage_access::StorePacking;
use wadray::{Ray, Wad};

#[test]
fn test_display_and_debug() {
    let h = Health { threshold: 1_u128.into(), ltv: 2_u128.into(), value: 3_u128.into(), debt: 4_u128.into() };
    let expected = "Health { threshold: 1, ltv: 2, value: 3, debt: 4 }";
    assert_eq!(format!("{}", h), expected, "Health display");
    assert_eq!(format!("{:?}", h), expected, "Health debug");

    let y = YangBalance { yang_id: 123, amount: 456_u128.into() };
    let expected = "YangBalance { yang_id: 123, amount: 456 }";
    assert_eq!(format!("{}", y), expected, "YangBalance display");
    assert_eq!(format!("{:?}", y), expected, "YangBalance debug");

    let t = Trove { charge_from: 123, last_rate_era: 456, debt: 789_u128.into() };
    let expected = "Trove { charge_from: 123, last_rate_era: 456, debt: 789 }";
    assert_eq!(format!("{}", t), expected, "Trove display");
    assert_eq!(format!("{:?}", t), expected, "Trove debug");

    let d = DistributionInfo { asset_amt_per_share: 123, error: 456 };
    let expected = "DistributionInfo { asset_amt_per_share: 123, error: 456 }";
    assert_eq!(format!("{}", d), expected, "DistributionInfo display");
    assert_eq!(format!("{:?}", d), expected, "DistributionInfo debug");

    let p = Provision { epoch: 123, shares: 456_u128.into() };
    let expected = "Provision { epoch: 123, shares: 456 }";
    assert_eq!(format!("{}", p), expected, "Provision display");
    assert_eq!(format!("{:?}", p), expected, "Provision debug");

    let r = Request { timestamp: 123, timelock: 456, is_valid: true };
    let expected = "Request { timestamp: 123, timelock: 456, is_valid: true }";
    assert_eq!(format!("{}", r), expected, "Provision display");
    assert_eq!(format!("{:?}", r), expected, "Provision debug");
}

#[test]
fn test_is_healthy() {
    let h = Health { threshold: 1_u128.into(), ltv: 0_u128.into(), value: 1_u128.into(), debt: 0_u128.into() };
    assert(h.is_healthy(), 'is_healthy #1');

    let h = Health { threshold: 1_u128.into(), ltv: 1_u128.into(), value: 1_u128.into(), debt: 1_u128.into() };
    assert(h.is_healthy(), 'is_healthy #2');

    let h = Health { threshold: 1_u128.into(), ltv: 2_u128.into(), value: 1_u128.into(), debt: 2_u128.into() };
    assert(!h.is_healthy(), 'is_healthy #3');
}

#[test]
fn test_trove_packing() {
    let charge_from: u64 = 0x8000040000000000;
    let last_rate_era: u64 = 0xea8888888888888;
    let debt: Wad = 0xffffffffffffffffffffffff_u128.into();
    let trove = Trove { charge_from, last_rate_era, debt };
    let unpacked: Trove = StorePacking::unpack(StorePacking::pack(trove));
    assert_eq!(trove, unpacked, "trove packing failed");
}

#[test]
fn test_distribution_info_packing() {
    // using only 127 bits
    let asset_amt_per_share: u128 = 0x7ffffffffffffffffffffffffffffffd;
    // using only 123 bits
    let error: u128 = 0x7fffffffffffffffffffffffffffff0;
    let distribution_info = DistributionInfo { asset_amt_per_share, error };
    let unpacked: DistributionInfo = StorePacking::unpack(StorePacking::pack(distribution_info));
    assert_eq!(distribution_info, unpacked, "distribution_info 1 packing failed");

    // error should be capped to 2**123-1
    let max_error: u128 = 0x7ffffffffffffffffffffffffffffff;
    let too_big_error: u128 = max_error + 1;

    let distribution_info = DistributionInfo { asset_amt_per_share, error: too_big_error };
    let unpacked: DistributionInfo = StorePacking::unpack(StorePacking::pack(distribution_info));
    assert_eq!(
        distribution_info.asset_amt_per_share,
        unpacked.asset_amt_per_share,
        "distribution_info 2 asset_amt_per_share packing failed",
    );
    assert_eq!(unpacked.error, max_error, "distribution_info 2 error packing failed");
}

#[test]
fn test_provision_packing() {
    let epoch: u32 = 0x80004000;
    let shares: Wad = 0xffffffffffffffffffffffff_u128.into();
    let provision = Provision { epoch, shares };
    let unpacked: Provision = StorePacking::unpack(StorePacking::pack(provision));
    assert_eq!(provision, unpacked, "provision epoch packing failed");
}

#[test]
fn test_request_packing() {
    let timestamp: u64 = 0x8000040000000000;
    let timelock: u64 = 0xea8888888888888;
    let is_valid = true;
    let request = Request { timestamp, timelock, is_valid };
    let unpacked: Request = StorePacking::unpack(StorePacking::pack(request));
    assert_eq!(request, unpacked, "request packing failed");
}

#[test]
fn test_reference_pool_state_packing() {
    let state = ReferencePoolState {
        consecutive_live_obs: Bounded::<u8>::MAX, last_obs_ts: Bounded::<u64>::MAX, was_degraded: true,
    };
    let unpacked: ReferencePoolState = StorePacking::unpack(StorePacking::pack(state));
    assert_eq!(state, unpacked, "ref pool state packing failed #1");

    let state = ReferencePoolState { consecutive_live_obs: 0, last_obs_ts: 0, was_degraded: false };
    let unpacked: ReferencePoolState = StorePacking::unpack(StorePacking::pack(state));
    assert_eq!(state, unpacked, "ref pool state packing failed #2");

    let state = ReferencePoolState { consecutive_live_obs: 3, last_obs_ts: 1735689600, was_degraded: true };
    let unpacked: ReferencePoolState = StorePacking::unpack(StorePacking::pack(state));
    assert_eq!(state, unpacked, "ref pool state packing failed #3");
}

#[test]
#[fuzzer(runs: 256, seed: 20261105)]
fn test_reference_pool_state_packing_round_trip(consecutive_live_obs: u8, last_obs_ts: u64, was_degraded: u8) {
    let state = ReferencePoolState { consecutive_live_obs, last_obs_ts, was_degraded: was_degraded % 2 == 1 };
    let unpacked: ReferencePoolState = StorePacking::unpack(StorePacking::pack(state));
    assert_eq!(state, unpacked, "ref pool state round trip failed");
}

// Three distinct addresses, so a swap between the address slots is caught
fn sample_reference_pool(
    fee: u128, tick_spacing: u128, minimum_liquidity: u128, token0_decimals: u8, token1_decimals: u8,
) -> ReferencePool {
    ReferencePool {
        pool_key: PoolKey {
            token0: 'token0'.try_into().unwrap(),
            token1: 'token1'.try_into().unwrap(),
            fee,
            tick_spacing,
            extension: 'extension'.try_into().unwrap(),
        },
        minimum_liquidity,
        token0_decimals,
        token1_decimals,
    }
}

// Slots never written read as the unconfigured asset (token0 0), and every field keeps the full
// width of its packed field (the tick spacing at its asserted 32 bits)
#[test]
fn test_reference_pool_packing() {
    let unconfigured = ReferencePool {
        pool_key: PoolKey {
            token0: Zero::zero(), token1: Zero::zero(), fee: 0, tick_spacing: 0, extension: Zero::zero(),
        },
        minimum_liquidity: 0,
        token0_decimals: 0,
        token1_decimals: 0,
    };
    let unpacked: ReferencePool = StorePacking::unpack((Zero::zero(), Zero::zero(), Zero::zero(), 0, 0_u128));
    assert_eq!(unpacked, unconfigured, "zero slots are not unconfigured");

    let widest = sample_reference_pool(
        Bounded::<u128>::MAX, Bounded::<u32>::MAX.into(), Bounded::<u128>::MAX, Bounded::<u8>::MAX, Bounded::<u8>::MAX,
    );
    let unpacked: ReferencePool = StorePacking::unpack(StorePacking::pack(widest));
    assert_eq!(widest, unpacked, "reference pool packing failed");
}

#[test]
#[fuzzer(runs: 256, seed: 20261110)]
fn test_reference_pool_packing_round_trip(
    fee: u128, tick_spacing: u32, minimum_liquidity: u128, token0_decimals: u8, token1_decimals: u8,
) {
    let reference_pool = sample_reference_pool(
        fee, tick_spacing.into(), minimum_liquidity, token0_decimals, token1_decimals,
    );
    let unpacked: ReferencePool = StorePacking::unpack(StorePacking::pack(reference_pool));
    assert_eq!(reference_pool, unpacked, "reference pool round trip failed");
}

#[test]
#[should_panic(expected: 'ReferencePool field too wide')]
fn test_reference_pool_packing_rejects_wide_tick_spacing() {
    let reference_pool = sample_reference_pool(0, 0x100000000, 1, 18, 18);
    let _packed: (ContractAddress, ContractAddress, ContractAddress, felt252, u128) = StorePacking::pack(
        reference_pool,
    );
}

fn sample_yang_config(
    class: YangAdapterClass,
    asset_decimals: u8,
    next_suspension_check: u64,
    delisted: bool,
    last_asset_amt_per_yang: u128,
) -> YangConfig {
    YangConfig {
        class,
        asset_decimals,
        gate: 'gate'.try_into().unwrap(),
        next_suspension_check,
        delisted,
        last_asset_amt_per_yang: last_asset_amt_per_yang.into(),
    }
}

// Slots never written read as an unclassed yang with its suspension unread and no price stored,
// and every field keeps its full width under every class and delisted flag
#[test]
fn test_yang_config_packing() {
    let unclassed = YangConfig {
        class: YangAdapterClass::None,
        asset_decimals: 0,
        gate: Zero::zero(),
        next_suspension_check: 0,
        delisted: false,
        last_asset_amt_per_yang: Zero::zero(),
    };
    let unpacked: YangConfig = StorePacking::unpack((0, Zero::zero()));
    assert_eq!(unpacked, unclassed, "zero slots are not unclassed");

    let classes: Array<YangAdapterClass> = array![
        YangAdapterClass::None, YangAdapterClass::Independent, YangAdapterClass::Native,
    ];
    for class in classes {
        for delisted in array![false, true] {
            let widest = sample_yang_config(
                class, Bounded::<u8>::MAX, Bounded::<u64>::MAX, delisted, Bounded::<u128>::MAX,
            );
            let unpacked: YangConfig = StorePacking::unpack(StorePacking::pack(widest));
            assert_eq!(unpacked, widest, "yang config packing failed");
        }
    }
}

#[test]
#[fuzzer(runs: 256, seed: 20261111)]
fn test_yang_config_packing_round_trip(
    class: u8, asset_decimals: u8, next_suspension_check: u64, delisted: u8, last_asset_amt_per_yang: u128,
) {
    let class: YangAdapterClass = match class % 3 {
        0 => YangAdapterClass::None,
        1 => YangAdapterClass::Independent,
        _ => YangAdapterClass::Native,
    };
    let config = sample_yang_config(
        class, asset_decimals, next_suspension_check, delisted % 2 == 1, last_asset_amt_per_yang,
    );
    let unpacked: YangConfig = StorePacking::unpack(StorePacking::pack(config));
    assert_eq!(unpacked, config, "yang config round trip failed");
}

// A slot pair never written reads as an unconfigured asset (pair ID 0), and every field keeps its
// full packed width under each aggregation mode
#[test]
fn test_independent_asset_config_packing() {
    let unconfigured = IndependentAssetConfig {
        pair_settings: PairSettings { pair_id: 0, aggregation_mode: AggregationMode::Median }, decimals: 0,
    };
    let unpacked: IndependentAssetConfig = StorePacking::unpack((0, 0_u16));
    assert_eq!(unpacked, unconfigured, "zero slots not unconfigured");

    let modes: Array<AggregationMode> = array![
        AggregationMode::Median, AggregationMode::Mean, AggregationMode::ConversionRate, AggregationMode::Error,
    ];
    for aggregation_mode in modes {
        let settings = IndependentAssetConfig {
            pair_settings: PairSettings { pair_id: -1, aggregation_mode }, decimals: Bounded::<u8>::MAX,
        };
        let unpacked: IndependentAssetConfig = StorePacking::unpack(StorePacking::pack(settings));
        assert_eq!(unpacked, settings, "asset settings packing failed");
    }
}

#[test]
#[fuzzer(runs: 256, seed: 20261110)]
fn test_independent_asset_config_packing_round_trip(pair_id: felt252, mode: u8, decimals: u8) {
    let aggregation_mode: AggregationMode = match mode % 4 {
        0 => AggregationMode::Median,
        1 => AggregationMode::Mean,
        2 => AggregationMode::ConversionRate,
        _ => AggregationMode::Error,
    };
    let settings = IndependentAssetConfig { pair_settings: PairSettings { pair_id, aggregation_mode }, decimals };
    let unpacked: IndependentAssetConfig = StorePacking::unpack(StorePacking::pack(settings));
    assert_eq!(unpacked, settings, "asset settings round trip");
}

// A slot pair never written reads as a reading that has already expired
#[test]
fn test_twap_reading_packing() {
    let unread = TwapReading { twap: Zero::zero(), latest_checkpoint_index: 0, valid_until: 0 };
    let unpacked: TwapReading = StorePacking::unpack(0_u256);
    assert_eq!(unpacked, unread, "zero slots not unread");
}

#[test]
#[fuzzer(runs: 256, seed: 20261119)]
fn test_twap_reading_packing_round_trip(twap: u128, latest_checkpoint_index: u64, valid_until: u64) {
    let reading = TwapReading { twap: twap.into(), latest_checkpoint_index, valid_until };
    let unpacked: TwapReading = StorePacking::unpack(StorePacking::pack(reading));
    assert_eq!(unpacked, reading, "TWAP reading round trip");
}

// Both fields keep their full packed width
#[test]
fn test_price_validity_thresholds_packing() {
    let widest = PriceValidityThresholds { freshness: Bounded::<u64>::MAX, sources: Bounded::<u32>::MAX };
    let unpacked: PriceValidityThresholds = StorePacking::unpack(StorePacking::pack(widest));
    assert_eq!(unpacked, widest, "thresholds packing failed");
}

#[test]
#[fuzzer(runs: 256, seed: 20261118)]
fn test_price_validity_thresholds_packing_round_trip(freshness: u64, sources: u32) {
    let thresholds = PriceValidityThresholds { freshness, sources };
    let unpacked: PriceValidityThresholds = StorePacking::unpack(StorePacking::pack(thresholds));
    assert_eq!(unpacked, thresholds, "thresholds round trip");
}

// A slot never written reads as no streak, and every kind keeps its count at the full width
#[test]
fn test_consecutive_clamps_packing() {
    let unpacked: ConsecutiveClamps = StorePacking::unpack(0_u64);
    assert_eq!(unpacked, ConsecutiveClamps::None, "zero slot is not None");

    let max: u32 = Bounded::<u32>::MAX;
    // a paused streak's disputed clamps have the 29 bits above the kind
    let max_disputed_clamps: u32 = 0x1fffffff;
    let streaks: Array<ConsecutiveClamps> = array![
        ConsecutiveClamps::None,
        ConsecutiveClamps::Up(0),
        ConsecutiveClamps::Up(max),
        ConsecutiveClamps::Down(max),
        ConsecutiveClamps::DownAccelerated(max),
        ConsecutiveClamps::DownAcceleratedPaused(DownAcceleratedPause { accelerated_clamps: 0, disputed_clamps: 1 }),
        ConsecutiveClamps::DownAcceleratedPaused(
            DownAcceleratedPause { accelerated_clamps: max, disputed_clamps: max_disputed_clamps },
        ),
    ];
    for streak in streaks {
        let unpacked: ConsecutiveClamps = StorePacking::unpack(StorePacking::pack(streak));
        assert_eq!(streak, unpacked, "consecutive clamps packing failed");
    }
}

// A slot never written reads as interval zero, and every field keeps the full width of its packed
// field: 128 bits for the price, 32 per interval and 59 for the clamp streak, which leaves 24
// for a paused streak's disputed clamps
#[test]
fn test_up_frozen_bound_packing() {
    let unpacked: UpFrozenBound = StorePacking::unpack(0);
    assert_eq!(unpacked, Default::default(), "zero slot is not empty");

    let widest_interval: u64 = Bounded::<u32>::MAX.into();
    let bound = UpFrozenBound {
        interval: widest_interval,
        last_interval: widest_interval,
        price: Bounded::<u128>::MAX.into(),
        consecutive_clamps: ConsecutiveClamps::DownAcceleratedPaused(
            DownAcceleratedPause { accelerated_clamps: Bounded::<u32>::MAX, disputed_clamps: 0xffffff },
        ),
    };
    let unpacked: UpFrozenBound = StorePacking::unpack(StorePacking::pack(bound));
    assert_eq!(bound, unpacked, "up frozen bound packing failed #1");

    let bound = UpFrozenBound {
        interval: 977000,
        last_interval: 976998,
        price: 123456789012345678901_u128.into(),
        consecutive_clamps: ConsecutiveClamps::Up(2),
    };
    let unpacked: UpFrozenBound = StorePacking::unpack(StorePacking::pack(bound));
    assert_eq!(bound, unpacked, "up frozen bound packing failed #2");
}

// A clamp streak past its 59-bit field would not fit the felt with the price
#[test]
#[should_panic(expected: 'UpFrozenBound field too wide')]
fn test_up_frozen_bound_packing_rejects_wide_streak() {
    let bound = UpFrozenBound {
        interval: 1,
        last_interval: 1,
        price: 1_u128.into(),
        consecutive_clamps: ConsecutiveClamps::DownAcceleratedPaused(
            DownAcceleratedPause { accelerated_clamps: 1, disputed_clamps: 0x1000000 },
        ),
    };
    let _packed: felt252 = StorePacking::pack(bound);
}

// Every field at the full width of its packed field: 96 bits per Ray, 32 bits per interval
#[test]
fn test_guard_params_packing() {
    let widest_ray: Ray = 0xffffffffffffffffffffffff_u128.into();
    let widest_interval: u64 = Bounded::<u32>::MAX.into();
    let params = GuardParams {
        up_speed_limit: widest_ray,
        down_speed_limit: widest_ray,
        depth_band_ceiling: widest_ray,
        depth_band_floor: widest_ray,
        minimum_depth_band_intervals: widest_interval,
        max_lookback_intervals: widest_interval,
    };
    let unpacked: GuardParams = StorePacking::unpack(StorePacking::pack(params));
    assert_eq!(params, unpacked, "guard params packing failed");
}

#[test]
#[fuzzer(runs: 256, seed: 20261105)]
fn test_guard_params_packing_round_trip(
    up_speed_limit: u128,
    down_speed_limit: u128,
    depth_band_ceiling: u128,
    depth_band_floor: u128,
    minimum_depth_band_intervals: u32,
    max_lookback_intervals: u32,
) {
    let width: u128 = 0x1000000000000000000000000;
    let params = GuardParams {
        up_speed_limit: (up_speed_limit % width).into(),
        down_speed_limit: (down_speed_limit % width).into(),
        depth_band_ceiling: (depth_band_ceiling % width).into(),
        depth_band_floor: (depth_band_floor % width).into(),
        minimum_depth_band_intervals: minimum_depth_band_intervals.into(),
        max_lookback_intervals: max_lookback_intervals.into(),
    };
    let unpacked: GuardParams = StorePacking::unpack(StorePacking::pack(params));
    assert_eq!(params, unpacked, "guard params round trip failed");
}

// A Ray past its 96-bit field would spill into the neighbouring interval
#[test]
#[should_panic(expected: 'GuardParams field too wide')]
fn test_guard_params_packing_rejects_wide_ray() {
    let in_width: Ray = 1_u128.into();
    let params = GuardParams {
        up_speed_limit: 0x1000000000000000000000000_u128.into(),
        down_speed_limit: in_width,
        depth_band_ceiling: in_width,
        depth_band_floor: in_width,
        minimum_depth_band_intervals: 1,
        max_lookback_intervals: 1,
    };
    let _packed: (felt252, felt252) = StorePacking::pack(params);
}

// Slots never written read as the empty cache (timestamp 0), and the empty cache packs to zero slots, so clearing it
// leaves no state diff; every field keeps the full width of its packed field
#[test]
fn test_median_oracle_token_price_packing() {
    let empty: MedianOracleTokenPrice = Default::default();
    let unpacked: MedianOracleTokenPrice = StorePacking::unpack((0_u128, 0));
    assert_eq!(unpacked, empty, "zero slots are not the empty cache");
    let packed: (u128, felt252) = StorePacking::pack(empty);
    assert_eq!(packed, (0, 0), "empty cache is not zero slots");

    let widest: MedianOracleTokenPrice = MedianOracleTokenPrice {
        timestamp: Bounded::<u64>::MAX, price: Bounded::<u256>::MAX, quote_decimals: Bounded::<u8>::MAX,
    };
    let unpacked: MedianOracleTokenPrice = StorePacking::unpack(StorePacking::pack(widest));
    assert_eq!(widest, unpacked, "median price packing failed");
}

#[test]
#[fuzzer(runs: 256, seed: 20261116)]
fn test_median_oracle_token_price_packing_round_trip(
    timestamp: u64, price_low: u128, price_high: u128, quote_decimals: u8,
) {
    let median_oracle_token_price: MedianOracleTokenPrice = MedianOracleTokenPrice {
        timestamp, price: u256 { low: price_low, high: price_high }, quote_decimals,
    };
    let unpacked: MedianOracleTokenPrice = StorePacking::unpack(StorePacking::pack(median_oracle_token_price));
    assert_eq!(median_oracle_token_price, unpacked, "median price round trip failed");
}
