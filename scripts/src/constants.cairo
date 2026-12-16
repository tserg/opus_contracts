use opus::constants;
use opus::types::ekubo::PoolKey;
use opus::types::pragma::{AggregationMode, PairSettings};
use starknet::ClassHash;
use wadray::{RAY_PERCENT, WAD_ONE};
use crate::addresses;

pub const MAX_FEE: felt252 = 9999999999999999999999;

// Constants for Shrine
pub const INITIAL_DEBT_CEILING: u128 = 1000000 * WAD_ONE; // 1_000_000 (Wad)
pub const MINIMUM_TROVE_VALUE: u128 = 100 * WAD_ONE; // 100 (Wad)

// Constants for Pragma spot
pub const PRAGMA_FRESHNESS_THRESHOLD: u64 = 3600; // 1 hour
pub const PRAGMA_SOURCES_THRESHOLD: u32 = 3;

// Constants for the Independent adapter
pub const INDEPENDENT_EPSILON: u128 = 3 * RAY_PERCENT; // 3% source-agreement tolerance (Ray)

// Constants for devnet mock quote tokens
pub const DAI_INITIAL_SUPPLY: u128 = 1000000000000000000000000; // 1,000,000 (10**18)
pub const USDT_INITIAL_SUPPLY: u128 = 1000000000000; // 1,000,000 (10**6)
// Devnet mock oracle token for the Native adapter
pub const EKUBO_INITIAL_SUPPLY: u128 = 1000000000000000000000000; // 1,000,000 (10**18)

// Constants for yangs
pub const INITIAL_ETH_AMT: u128 = 1000000000; // 10 ** 9
pub const INITIAL_STRK_AMT: u128 = 1000000000; // 10 ** 9
pub const INITIAL_WBTC_AMT: u128 = 10000; // 10 ** 4
pub const INITIAL_WSTETH_AMT: u128 = 1000000000; // 10 ** 9

pub const INITIAL_ETH_ASSET_MAX: u128 = 600 * WAD_ONE; // 600 (Wad)
pub const INITIAL_ETH_THRESHOLD: u128 = 85 * RAY_PERCENT; // 85% (Ray)
pub const INITIAL_ETH_PRICE: u128 = 3400 * WAD_ONE; // 3_400 (Wad)
pub const INITIAL_ETH_BASE_RATE: u128 = 3 * RAY_PERCENT; // 3% (Ray)

pub const INITIAL_STRK_ASSET_MAX: u128 = 600000 * WAD_ONE; // 600_000 (Wad)
pub const INITIAL_STRK_THRESHOLD: u128 = 63 * RAY_PERCENT; // 63% (Ray)
pub const INITIAL_STRK_PRICE: u128 = 700000000000000000; // 0.70 (Wad)
pub const INITIAL_STRK_BASE_RATE: u128 = 7 * RAY_PERCENT; // 7% (Ray)

pub const INITIAL_WBTC_ASSET_MAX: u128 = 500000000; // 5 (10 ** 8)
pub const INITIAL_WBTC_THRESHOLD: u128 = 78 * RAY_PERCENT; // 78% (Ray)
pub const INITIAL_WBTC_PRICE: u128 = 62000 * WAD_ONE; // 62_000 (Wad)
pub const INITIAL_WBTC_BASE_RATE: u128 = 4 * RAY_PERCENT; // 4% (Ray)

pub const INITIAL_WSTETH_ASSET_MAX: u128 = 40 * WAD_ONE; // 40 (Wad)
pub const INITIAL_WSTETH_THRESHOLD: u128 = 79 * RAY_PERCENT; // 79% (Ray)
pub const INITIAL_WSTETH_PRICE: u128 = 4000 * WAD_ONE; // 4_000 (Wad)
pub const INITIAL_WSTETH_BASE_RATE: u128 = 47500000000000000000000000; // 4.75% (Ray)

// Constants for restricted Transmuter
pub const USDC_TRANSMUTER_RESTRICTED_DEBT_CEILING: u128 = 250000 * WAD_ONE; // 250,000 (Wad)

// Constants for mocks
pub const USDC_INITIAL_SUPPLY: u128 = 1000000000000; // 1,000,000 (10**6)
pub const WBTC_INITIAL_SUPPLY: u128 = 2099999997690000; // approx. 21_000_000 * 10 ** 8

// Constants for Pragma oracle adapter
pub const PRAGMA_ETH_PAIR_SETTINGS: PairSettings = PairSettings {
    pair_id: constants::ETH_USD_PAIR_ID, aggregation_mode: AggregationMode::Median,
};
pub const PRAGMA_STRK_PAIR_SETTINGS: PairSettings = PairSettings {
    pair_id: constants::STRK_USD_PAIR_ID, aggregation_mode: AggregationMode::Median,
};
pub const PRAGMA_WBTC_PAIR_SETTINGS: PairSettings = PairSettings {
    pair_id: constants::WBTC_USD_PAIR_ID, aggregation_mode: AggregationMode::Median,
};
pub const PRAGMA_WSTETH_PAIR_SETTINGS: PairSettings = PairSettings {
    pair_id: constants::WSTETH_USD_PAIR_ID, aggregation_mode: AggregationMode::Median,
};
pub const PRAGMA_XSTRK_PAIR_SETTINGS: PairSettings = PairSettings {
    pair_id: constants::XSTRK_USD_PAIR_ID, aggregation_mode: AggregationMode::ConversionRate,
};
pub const PRAGMA_SSTRK_PAIR_SETTINGS: PairSettings = PairSettings {
    pair_id: constants::SSTRK_USD_PAIR_ID, aggregation_mode: AggregationMode::ConversionRate,
};
pub const PRAGMA_TBTC_PAIR_SETTINGS: PairSettings = PairSettings {
    pair_id: constants::BTC_USD_PAIR_ID, aggregation_mode: AggregationMode::Median,
};
pub const PRAGMA_SOLVBTC_PAIR_SETTINGS: PairSettings = PairSettings {
    pair_id: constants::BTC_USD_PAIR_ID, aggregation_mode: AggregationMode::Median,
};
// LBTC is priced on BTC/USD: Pragma's LBTC/USD reads two sources, under the floor of three, so its reading is never
// valid, and LBTC is being delisted
pub const PRAGMA_LBTC_PAIR_SETTINGS: PairSettings = PairSettings {
    pair_id: constants::BTC_USD_PAIR_ID, aggregation_mode: AggregationMode::Median,
};
pub const PRAGMA_UNIBTC_PAIR_SETTINGS: PairSettings = PairSettings {
    pair_id: constants::BTC_USD_PAIR_ID, aggregation_mode: AggregationMode::Median,
};
pub const PRAGMA_XWBTC_PAIR_SETTINGS: PairSettings = PairSettings {
    pair_id: constants::XWBTC_PAIR_ID, aggregation_mode: AggregationMode::ConversionRate,
};
pub const PRAGMA_XTBTC_PAIR_SETTINGS: PairSettings = PairSettings {
    pair_id: constants::XTBTC_PAIR_ID, aggregation_mode: AggregationMode::ConversionRate,
};
pub const PRAGMA_XLBTC_PAIR_SETTINGS: PairSettings = PairSettings {
    pair_id: constants::XLBTC_PAIR_ID, aggregation_mode: AggregationMode::ConversionRate,
};
pub const PRAGMA_XSBTC_PAIR_SETTINGS: PairSettings = PairSettings {
    pair_id: constants::XSBTC_PAIR_ID, aggregation_mode: AggregationMode::ConversionRate,
};

// Constants for the Native adapter's reference pools on mainnet. A pool key's tokens are sorted by address.
//
// Each minimum liquidity is the pool's full-range liquidity at block 19,496,515 (20 December 2026), read from
// Ekubo Core as the liquidity that enters at the lowest tick: full-range liquidity is in range at every price, so a
// swap cannot take an observation below the minimum.
// The full-range liquidity of each pool is held by the token's team so the pool reads dead once the team withdraws it. 

// LORDS/ETH, 1% fee, no extension
pub const LORDS_REFERENCE_POOL: PoolKey = PoolKey {
    token0: addresses::mainnet::LORDS_TOKEN,
    token1: addresses::ETH,
    fee: 0x28f5c28f5c28f5c28f5c28f5c28f5c2,
    tick_spacing: 19802,
    extension: 0.try_into().unwrap(),
};
pub const LORDS_REFERENCE_POOL_MINIMUM_LIQUIDITY: u128 = 13581583839242467564361;

// SURVIVOR/USDC (native USDC), 3% fee, TWAMM extension: pool
pub const SURVIVOR_REFERENCE_POOL: PoolKey = PoolKey {
    token0: addresses::mainnet::USDC,
    token1: addresses::mainnet::SURVIVOR_TOKEN,
    fee: 0x7ae147ae147ae147ae147ae147ae148,
    tick_spacing: 354892,
    extension: addresses::mainnet::EKUBO_TWAMM_EXTENSION,
};
pub const SURVIVOR_REFERENCE_POOL_MINIMUM_LIQUIDITY: u128 = 82208433329110654;

// Chain constants
pub const ERC20_CLASS_HASH: ClassHash = 0x11374319A6E07B4F2738FA3BFA8CF2181BFB0DBB4D800215BAA87B83A57877E
    .try_into()
    .unwrap();
