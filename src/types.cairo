use core::cmp::min;
use core::fmt::{Debug, Display, Error, Formatter};
use core::traits::DivRem;
use opus::interfaces::IAbsorber::IBlesserDispatcher;
use starknet::ContractAddress;
use starknet::storage_access::StorePacking;
use wadray::{Ray, Wad};

const TWO_POW_8: felt252 = 0x100;
const TWO_POW_32: felt252 = 0x100000000;
const TWO_POW_64: felt252 = 0x10000000000000000;
const TWO_POW_72: felt252 = 0x1000000000000000000;
const TWO_POW_123: felt252 = 0x8000000000000000000000000000000;
const TWO_POW_128: felt252 = 0x100000000000000000000000000000000;

const TWO_POW_8_U128: u128 = 0x100;
const TWO_POW_32_U128: u128 = 0x100000000;
const TWO_POW_40_U128: u128 = 0x10000000000;
const TWO_POW_64_U128: u128 = 0x10000000000000000;
const TWO_POW_72_U128: u128 = 0x1000000000000000000;
const TWO_POW_80_U128: u128 = 0x100000000000000000000;
const TWO_POW_96_U128: u128 = 0x1000000000000000000000000;

const TWO_POW_32_U64: u64 = 0x100000000;
const TWO_POW_59_U64: u64 = 0x800000000000000;

const TWO_POW_8_U16: u16 = 0x100;

pub impl DislayUsingDebug<T, impl TDebug: Debug<T>> of Display<T> {
    fn fmt(self: @T, ref f: Formatter) -> Result<(), Error> {
        TDebug::fmt(self, ref f)
    }
}

#[derive(Copy, Debug, Drop, PartialEq, Serde)]
pub enum YangSuspensionStatus {
    None,
    Temporary,
    Permanent,
}

#[derive(Copy, Debug, Drop, Serde)]
pub struct Health {
    // In the case of a trove, either:
    // 1. the base threshold at which the trove can be liquidated in normal mode; or
    // 2. the threshold at which the trove can be liquidated based on current on-chain
    //    conditions.
    //
    // In the case of Shrine, the base threshold for calculating recovery mode status
    pub threshold: Ray,
    // Debt as a percentage of value
    pub ltv: Ray,
    // Total value of collateral
    pub value: Wad,
    // Total amount of debt
    pub debt: Wad,
}

#[generate_trait]
pub impl HealthImpl of HealthTrait {
    fn is_healthy(self: @Health) -> bool {
        (*self.ltv) <= (*self.threshold)
    }
}

#[derive(Copy, Debug, Drop, Serde)]
pub struct YangBalance {
    pub yang_id: u32, //  ID of yang in Shrine
    pub amount: Wad // Amount of yang in Wad
}

#[derive(Copy, Drop, PartialEq, Serde)]
pub struct AssetBalance {
    pub address: ContractAddress, // Address of the ERC-20 asset
    pub amount: u128 // Amount of the asset in the asset's decimals
}

#[derive(Copy, Debug, Drop, PartialEq, Serde)]
pub struct Trove {
    pub charge_from: u64, // Time ID (timestamp // TIME_ID_INTERVAL) for start of next accumulated interest calculation
    pub last_rate_era: u64,
    pub debt: Wad // Normalized debt
}

impl TroveStorePacking of StorePacking<Trove, u256> {
    fn pack(value: Trove) -> u256 {
        (value.charge_from.into()
            + (value.last_rate_era.into() * TWO_POW_64.into())
            + (value.debt.into() * TWO_POW_128.into()))
    }

    fn unpack(value: u256) -> Trove {
        let shift: u256 = TWO_POW_64.into();
        let shift: NonZero<u256> = shift.try_into().unwrap();
        let (rest, charge_from) = DivRem::div_rem(value, shift);
        let (debt, last_rate_era) = DivRem::div_rem(rest, shift);

        Trove {
            charge_from: charge_from.try_into().unwrap(),
            last_rate_era: last_rate_era.try_into().unwrap(),
            debt: debt.try_into().unwrap(),
        }
    }
}

//
// Absorber
//

// For blessings, the `asset_amt_per_share` is a cumulative value that is updated until the given epoch ends
#[derive(Copy, Debug, Drop, PartialEq, Serde)]
pub struct DistributionInfo {
    // Amount of asset in its decimal precision per share wad
    // This is packed into bits 0 to 127.
    pub asset_amt_per_share: u128,
    // Error to be added to next distribution of rewards
    // This is packed into bits 128 to 251.
    // Note that the error should never approach close to 2 ** 123, but it is capped to this value anyway
    // to prevent redistributions from failing in this unlikely scenario, at the expense of providers
    // losing out on some rewards.
    pub error: u128,
}

// 2 ** 123 - 1
const MAX_DISTRIBUTION_INFO_ERROR: u128 = 0x7ffffffffffffffffffffffffffffff;

impl DistributionInfoStorePacking of StorePacking<DistributionInfo, felt252> {
    fn pack(value: DistributionInfo) -> felt252 {
        let capped_error: u128 = min(value.error, MAX_DISTRIBUTION_INFO_ERROR);
        value.asset_amt_per_share.into() + (capped_error.into() * TWO_POW_128)
    }

    fn unpack(value: felt252) -> DistributionInfo {
        let value: u256 = value.into();
        let shift: u256 = TWO_POW_128.into();
        let shift: NonZero<u256> = shift.try_into().unwrap();
        let (error, asset_amt_per_share) = DivRem::div_rem(value, shift);

        DistributionInfo {
            asset_amt_per_share: asset_amt_per_share.try_into().unwrap(), error: error.try_into().unwrap(),
        }
    }
}

#[derive(Copy, Drop, Serde, starknet::Store)]
pub struct Reward {
    pub asset: ContractAddress, // ERC20 address of token
    pub blesser: IBlesserDispatcher, // Address of contract implementing `IBlesser` for distributing the token to the absorber
    pub is_active: bool // Whether the blesser (vesting contract) should be called
}

#[derive(Copy, Debug, Drop, PartialEq, Serde)]
pub struct Provision {
    pub epoch: u32, // Epoch in which shares are issued
    pub shares: Wad // Amount of shares for provider in the above epoch
}

impl ProvisionStorePacking of StorePacking<Provision, felt252> {
    fn pack(value: Provision) -> felt252 {
        value.epoch.into() + (value.shares.into() * TWO_POW_32)
    }

    fn unpack(value: felt252) -> Provision {
        let value: u256 = value.into();
        let shift: u256 = TWO_POW_32.into();
        let shift: NonZero<u256> = shift.try_into().unwrap();
        let (shares, epoch) = DivRem::div_rem(value, shift);

        Provision { epoch: epoch.try_into().unwrap(), shares: shares.try_into().unwrap() }
    }
}

#[derive(Copy, Debug, Drop, PartialEq, Serde)]
pub struct Request {
    pub timestamp: u64, // Timestamp of request
    pub timelock: u64, // Amount of time that needs to elapse after the timestamp before removal
    pub is_valid: bool // Whether the request is still valid i.e. provider has not called `remove` or `provide`
}

impl RequestStorePacking of StorePacking<Request, felt252> {
    fn pack(value: Request) -> felt252 {
        value.timestamp.into() + (value.timelock.into() * TWO_POW_64) + (value.is_valid.into() * TWO_POW_128)
    }

    fn unpack(value: felt252) -> Request {
        let value: u256 = value.into();
        let shift: u256 = TWO_POW_64.into();
        let shift: NonZero<u256> = shift.try_into().unwrap();
        let (rest, timestamp) = DivRem::div_rem(value, shift);
        let (is_valid, timelock) = DivRem::div_rem(rest, shift);

        Request {
            timestamp: timestamp.try_into().unwrap(), timelock: timelock.try_into().unwrap(), is_valid: is_valid == 1,
        }
    }
}

//
// Receptor
//

#[derive(Copy, Debug, Drop, PartialEq, Serde, starknet::Store)]
pub struct QuoteTokenInfo {
    pub address: ContractAddress,
    pub decimals: u8,
}

// A pair for the Ekubo oracle to price with no pessimism applied: `asset` in `counterpart` terms, with both tokens'
// decimals supplied by the caller so pricing it makes no token calls
#[derive(Copy, Debug, Drop, PartialEq, Serde)]
pub struct TokenPair {
    pub asset: ContractAddress,
    pub asset_decimals: u8,
    pub counterpart: ContractAddress,
    pub counterpart_decimals: u8,
}

// An asset for the Ekubo oracle to price, with its decimals supplied by the caller (cached at
// configuration) so pricing makes no token calls
#[derive(Copy, Debug, Drop, PartialEq, Serde)]
pub struct AssetInfo {
    pub address: ContractAddress,
    pub decimals: u8,
}

// An asset's prices from the Ekubo oracle with no pessimism applied: its median quote across the quote tokens over the
// spot window and over the TWAP duration. A zero (missing) quote participates in its window's median unchanged (median
// of {0, a, b} = min(a, b)), so a single pair without data cannot poison a window, and a zero price means at least two
// of the window's quotes are missing. A quote past the usable bound is the same: it counts as the highest, the median
// outvotes it as it does a zero one, and a price it carries reads zero. A pool without liquidity is neither: it reads
// its last tick, which anyone can move for free, so its quote votes
#[derive(Copy, Debug, Drop, PartialEq, Serde)]
pub struct RawPrices {
    pub spot: Wad,
    pub twap: Wad,
}

//
// Pragma
//

pub mod pragma {
    use core::traits::DivRem;
    use starknet::storage_access::StorePacking;
    use wadray::Wad;
    use super::{TWO_POW_64_U128, TWO_POW_8_U16};

    #[derive(Copy, Debug, Drop, Hash, PartialEq, Serde)]
    pub enum AggregationMode {
        Median,
        Mean,
        ConversionRate,
        Error,
    }

    #[derive(Copy, Drop, Serde)]
    pub enum DataType {
        SpotEntry: felt252,
        FutureEntry: (felt252, u64),
        GenericEntry: felt252,
    }

    #[derive(Copy, Default, Drop, Serde)]
    pub struct PragmaPricesResponse {
        pub price: u128,
        pub decimals: u32,
        pub last_updated_timestamp: u64,
        pub num_sources_aggregated: u32,
        pub expiration_timestamp: Option<u64>,
    }

    // Pragma's record of a pair's aggregate at a point in time; a pair's TWAP is computed from the
    // checkpoints in its window
    #[derive(Copy, Drop, Serde)]
    pub struct Checkpoint {
        pub timestamp: u64,
        pub value: u128,
        pub aggregation_mode: AggregationMode,
        pub num_sources_aggregated: u32,
    }

    #[derive(Copy, Debug, Drop, PartialEq, Serde)]
    pub struct PriceValidityThresholds {
        // the maximum number of seconds between block timestamp and
        // the last update timestamp (as reported by Pragma) for which
        // we consider a price update valid
        pub freshness: u64,
        // the minimum number of data publishers used to aggregate the
        // price value
        pub sources: u32,
    }

    // One slot instead of the derived two, with the freshness in bits 0-63 and the sources in
    // bits 64-95
    impl PriceValidityThresholdsStorePacking of StorePacking<PriceValidityThresholds, u128> {
        fn pack(value: PriceValidityThresholds) -> u128 {
            value.freshness.into() + value.sources.into() * TWO_POW_64_U128
        }

        fn unpack(value: u128) -> PriceValidityThresholds {
            let (sources, freshness): (u128, u128) = DivRem::div_rem(value, TWO_POW_64_U128.try_into().unwrap());

            PriceValidityThresholds { freshness: freshness.try_into().unwrap(), sources: sources.try_into().unwrap() }
        }
    }

    #[derive(Copy, Debug, Drop, PartialEq, Serde)]
    pub struct PairSettings {
        pub pair_id: felt252,
        pub aggregation_mode: AggregationMode,
    }

    // An Independent asset's Pragma pair settings, and its decimals, read from the token once at
    // configuration so that pricing makes no token calls
    #[derive(Copy, Debug, Drop, PartialEq)]
    pub struct IndependentAssetConfig {
        pub pair_settings: PairSettings,
        pub decimals: u8,
    }

    // Two slots instead of the derived three: the pair ID takes a full felt, and the rest fits a u16
    // with the decimals in bits 0-7 and the aggregation mode (Median = 0, Mean = 1,
    // ConversionRate = 2, Error = 3) in bits 8-9, so an asset never configured reads as pair ID 0
    impl IndependentAssetConfigStorePacking of StorePacking<IndependentAssetConfig, (felt252, u16)> {
        fn pack(value: IndependentAssetConfig) -> (felt252, u16) {
            let PairSettings { pair_id, aggregation_mode }: PairSettings = value.pair_settings;
            let aggregation_mode_index: u16 = match aggregation_mode {
                AggregationMode::Median => 0,
                AggregationMode::Mean => 1,
                AggregationMode::ConversionRate => 2,
                AggregationMode::Error => 3,
            };

            (pair_id, value.decimals.into() + aggregation_mode_index * TWO_POW_8_U16)
        }

        fn unpack(value: (felt252, u16)) -> IndependentAssetConfig {
            let (pair_id, packed): (felt252, u16) = value;
            let (aggregation_mode_index, decimals): (u16, u16) = DivRem::div_rem(
                packed, TWO_POW_8_U16.try_into().unwrap(),
            );
            let aggregation_mode: AggregationMode = match aggregation_mode_index {
                0 => AggregationMode::Median,
                1 => AggregationMode::Mean,
                2 => AggregationMode::ConversionRate,
                3 => AggregationMode::Error,
                _ => core::panic_with_felt252('Invalid aggregation mode'),
            };

            IndependentAssetConfig {
                pair_settings: PairSettings { pair_id, aggregation_mode }, decimals: decimals.try_into().unwrap(),
            }
        }
    }

    // A pair's TWAP depends only on the checkpoints at the two ends of its window, so a reading stands
    // until Pragma adds a checkpoint (`latest_checkpoint_index` moves) or the window's start reaches the
    // next checkpoint (at `valid_until`)
    #[derive(Copy, Debug, Drop, PartialEq)]
    pub struct TwapReading {
        pub twap: Wad,
        pub latest_checkpoint_index: u64,
        pub valid_until: u64,
    }

    // Two slots instead of the derived three: the TWAP takes the low limb, and the checkpoint index
    // (bits 0-63) and the expiry (bits 64-127) share the high one, so a pair never read has expired
    impl TwapReadingStorePacking of StorePacking<TwapReading, u256> {
        fn pack(value: TwapReading) -> u256 {
            u256 {
                low: value.twap.into(),
                high: value.latest_checkpoint_index.into() + value.valid_until.into() * TWO_POW_64_U128,
            }
        }

        fn unpack(value: u256) -> TwapReading {
            let (valid_until, latest_checkpoint_index): (u128, u128) = DivRem::div_rem(
                value.high, TWO_POW_64_U128.try_into().unwrap(),
            );

            TwapReading {
                twap: value.low.into(),
                latest_checkpoint_index: latest_checkpoint_index.try_into().unwrap(),
                valid_until: valid_until.try_into().unwrap(),
            }
        }
    }
}

//
// Seer
//

// The Seer's configuration of one yang: its oracle adapter class, what the Seer needs from the
// yang's Sentinel entry to scale a price to the yang — the gate holding its assets and the
// decimals of its token, both fixed once the yang is added and cached when it is classed — the
// Seer's cached reading of the yang's suspension in the Shrine, and the gate's asset amount per
// yang when the Seer last stored a price for the yang, from which it measures the rebase of a
// redistribution
#[derive(Copy, Drop, Debug, PartialEq)]
pub struct YangConfig {
    pub class: YangAdapterClass,
    // The decimals of the yang's token, at most 18 for a yang in the Sentinel: an asset amount
    // in them is scaled to wad precision; zero until the yang is classed
    pub asset_decimals: u8,
    // The gate holding the yang's assets; zero until the yang is classed
    pub gate: ContractAddress,
    // The time from which the Seer re-reads the yang's suspension status: before it, the Shrine
    // cannot have permanently suspended the yang; zero until the first reading
    pub next_suspension_check: u64,
    // Whether the Shrine has permanently suspended (delisted) the yang, which ends its pricing
    pub delisted: bool,
    // The gate's asset amount per yang, in wad, at the yang's last stored price; zero from the
    // yang's classing until the Seer stores a price for it
    pub last_asset_amt_per_yang: Wad,
}

// Two slots, read for every yang on every update and written when one of its readings moves:
// the first holds the last asset amount per yang in its low 128 bits and, above them, the class
// (0 None, 1 Independent, 2 Native), the next suspension check (64 bits), the delisted flag and
// the asset decimals, the last two from a byte boundary each; the gate takes the second slot.
// Slots never written read as an unclassed yang with its suspension unread and no price stored
impl YangConfigStorePacking of StorePacking<YangConfig, (felt252, ContractAddress)> {
    fn pack(value: YangConfig) -> (felt252, ContractAddress) {
        let YangConfig {
            class, asset_decimals, gate, next_suspension_check, delisted, last_asset_amt_per_yang,
        }: YangConfig = value;
        let class_index: u128 = match class {
            YangAdapterClass::None => 0,
            YangAdapterClass::Independent => 1,
            YangAdapterClass::Native => 2,
        };
        let delisted_index: u128 = if delisted {
            1
        } else {
            0
        };

        let flags: u128 = class_index
            + next_suspension_check.into() * TWO_POW_8_U128
            + delisted_index * TWO_POW_72_U128
            + asset_decimals.into() * TWO_POW_80_U128;
        let last_asset_amt_per_yang: u128 = last_asset_amt_per_yang.into();
        (last_asset_amt_per_yang.into() + flags.into() * TWO_POW_128, gate)
    }

    fn unpack(value: (felt252, ContractAddress)) -> YangConfig {
        let (packed_fields, gate): (felt252, ContractAddress) = value;
        let u256 { low: last_asset_amt_per_yang, high: flags }: u256 = packed_fields.into();
        let (rest, class_index): (u128, u128) = DivRem::div_rem(flags, TWO_POW_8_U128.try_into().unwrap());
        let (rest, next_suspension_check): (u128, u128) = DivRem::div_rem(rest, TWO_POW_64_U128.try_into().unwrap());
        let (asset_decimals, delisted_index): (u128, u128) = DivRem::div_rem(rest, TWO_POW_8_U128.try_into().unwrap());
        let class: YangAdapterClass = match class_index {
            0 => YangAdapterClass::None,
            1 => YangAdapterClass::Independent,
            2 => YangAdapterClass::Native,
            _ => core::panic_with_felt252('Invalid yang adapter class'),
        };

        YangConfig {
            class,
            asset_decimals: asset_decimals.try_into().unwrap(),
            gate,
            next_suspension_check: next_suspension_check.try_into().unwrap(),
            delisted: delisted_index == 1,
            last_asset_amt_per_yang: last_asset_amt_per_yang.into(),
        }
    }
}

//
// Seer class dispatch, price guard and oracle adapter types
//

#[derive(Copy, Default, Drop, Debug, Hash, PartialEq, Serde)]
pub enum YangAdapterClass {
    #[default]
    None, // unclassed: the Seer skips the yang and emits YangNotConfigured
    Independent,
    Native,
}

// The adapter's verdict on a candidate price, named for how it changes the guard's bounds:
// - `Exempt`: corroborated — the guard is bypassed (uncapped accept; clamp counters reset).
// - `Standard`: the configured speed band and depth band, unmodified
//   (uncorroborated or dissenting sources).
// - `DownAccelerated`: as `Standard`, but consecutive down-clamps accelerate the downside once the
//   asset's TWAP has fallen a down step below the trailing average — the down step and the depth
//   band's floor double per clamp (saturating at 100%), counting the clamps made before — the fast
//   lane for source-confirmed collapses.
// - `UpFrozen`: as `Standard`, but the upper bound is frozen at the last stored price —
//   an unverified candidate (degraded venue, or a failed or impossible sanity check)
//   cannot push the price up.
#[derive(Copy, Drop, Debug, PartialEq, Serde)]
pub enum BoundDirective {
    Exempt,
    Standard,
    DownAccelerated,
    UpFrozen,
}

// A class adapter's price for one asset: the price the Seer scales and guards, the asset's TWAP, and the directive.
// The guard reads the TWAP only under `DownAccelerated`, whose fall accelerates once the TWAP has fallen too
#[derive(Copy, Debug, Drop, PartialEq, Serde)]
pub struct ClassAdapterPrice {
    pub price: Wad,
    pub twap: Wad,
    pub directive: BoundDirective,
}

// The guard's per-yang clamp streak: the kind of the latest clamp and how many consecutive
// clamps of that kind it has made (holds included); an accepted candidate or a clamp of
// another kind ends the streak. Only the accelerated count feeds the acceleration multiplier —
// `Down` counts walking-pace falls (`Standard`, `UpFrozen`), so a disputed fall never arms the
// acceleration. A disputed fall pauses an accelerated streak instead of ending it: the streak keeps
// its accelerated count for the next confirmed clamp until enough disputed clamps in a row end it
// (`DISPUTED_CLAMPS_ENDING_ACCELERATION`), so confirmations need not be adjacent.
#[derive(Copy, Default, Drop, Debug, PartialEq, Serde)]
pub enum ConsecutiveClamps {
    #[default]
    None,
    Up: u32,
    Down: u32,
    DownAccelerated: u32,
    DownAcceleratedPaused: DownAcceleratedPause,
}

// An accelerated streak paused by `disputed_clamps` walking-pace clamps in a row (at least one)
#[derive(Copy, Drop, Debug, PartialEq, Serde)]
pub struct DownAcceleratedPause {
    pub accelerated_clamps: u32,
    pub disputed_clamps: u32,
}

// One slot instead of the derived variant-and-payload pair: the count in the low 32 bits (a
// paused streak's accelerated count), the kind (None = 0, Up = 1, Down = 2, DownAccelerated = 3,
// DownAcceleratedPaused = 4) in the next three and a paused streak's disputed clamps in the 29
// above them, so a slot never written reads as `None`
impl ConsecutiveClampsStorePacking of StorePacking<ConsecutiveClamps, u64> {
    fn pack(value: ConsecutiveClamps) -> u64 {
        match value {
            ConsecutiveClamps::None => 0,
            ConsecutiveClamps::Up(count) => TWO_POW_32_U64 + count.into(),
            ConsecutiveClamps::Down(count) => 2 * TWO_POW_32_U64 + count.into(),
            ConsecutiveClamps::DownAccelerated(count) => 3 * TWO_POW_32_U64 + count.into(),
            ConsecutiveClamps::DownAcceleratedPaused(pause) => (8 * pause.disputed_clamps.into() + 4) * TWO_POW_32_U64
                + pause.accelerated_clamps.into(),
        }
    }

    fn unpack(value: u64) -> ConsecutiveClamps {
        let (kind_and_disputed_clamps, count): (u64, u64) = DivRem::div_rem(value, TWO_POW_32_U64.try_into().unwrap());
        let (disputed_clamps, kind): (u64, u64) = DivRem::div_rem(kind_and_disputed_clamps, 8);
        let count: u32 = count.try_into().unwrap();

        match kind {
            0 => ConsecutiveClamps::None,
            1 => ConsecutiveClamps::Up(count),
            2 => ConsecutiveClamps::Down(count),
            3 => ConsecutiveClamps::DownAccelerated(count),
            4 => ConsecutiveClamps::DownAcceleratedPaused(
                DownAcceleratedPause {
                    accelerated_clamps: count, disputed_clamps: disputed_clamps.try_into().unwrap(),
                },
            ),
            _ => core::panic_with_felt252('Invalid ConsecutiveClamps kind'),
        }
    }
}

// A Native yang's price that the guard bounded under `UpFrozen`, kept for the `DownAccelerated`
// update later in its interval that replaces it: the interval it was stored for, the price the
// guard returned, and the interval of the price before it and the clamp streak it was bounded from
#[derive(Copy, Default, Drop, Debug, PartialEq)]
pub struct UpFrozenBound {
    pub interval: u64,
    pub last_interval: u64,
    pub price: Wad,
    pub consecutive_clamps: ConsecutiveClamps,
}

// One slot: the price is the felt's low 128 bits, and the 123 bits above them hold two 32-bit
// intervals (an interval index stays below 2^32 for epoch-scale timestamps) under the clamp
// streak's packing, which keeps 59 of its 64 bits — 24 for a paused streak's disputed clamps. A
// slot never written reads as interval zero, which no update is in
impl UpFrozenBoundStorePacking of StorePacking<UpFrozenBound, felt252> {
    fn pack(value: UpFrozenBound) -> felt252 {
        let consecutive_clamps: u64 = ConsecutiveClampsStorePacking::pack(value.consecutive_clamps);
        assert(consecutive_clamps < TWO_POW_59_U64, 'UpFrozenBound field too wide');
        let interval: u32 = value.interval.try_into().unwrap();
        let last_interval: u32 = value.last_interval.try_into().unwrap();

        let price: u128 = value.price.into();
        let intervals_and_consecutive_clamps: u128 = consecutive_clamps.into() * TWO_POW_64_U128
            + last_interval.into() * TWO_POW_32_U128
            + interval.into();
        price.into() + intervals_and_consecutive_clamps.into() * TWO_POW_128
    }

    fn unpack(value: felt252) -> UpFrozenBound {
        let u256 { low: price, high: intervals_and_consecutive_clamps }: u256 = value.into();
        let (consecutive_clamps, intervals): (u128, u128) = DivRem::div_rem(
            intervals_and_consecutive_clamps, TWO_POW_64_U128.try_into().unwrap(),
        );
        let (last_interval, interval): (u128, u128) = DivRem::div_rem(intervals, TWO_POW_32_U128.try_into().unwrap());

        UpFrozenBound {
            interval: interval.try_into().unwrap(),
            last_interval: last_interval.try_into().unwrap(),
            price: price.into(),
            consecutive_clamps: ConsecutiveClampsStorePacking::unpack(consecutive_clamps.try_into().unwrap()),
        }
    }
}

// The reason for bounding a candidate
#[derive(Copy, Drop, Debug, PartialEq, Serde)]
pub enum Bound {
    // the rate-of-change cap around the last stored price: per elapsed interval on an Up bound,
    // per stored price on a Down bound
    SpeedBandEdge,
    // the ceiling on an Up bound, the floor on a Down bound, around the trailing-average
    // memory — a candidate inside the depth band is simply accepted
    DepthBandEdge,
    // in `UpFrozen` directive, which freezes upward moves; on an Up bound when the lookback finds
    // no history to average, which holds rises; or when the depth band's edge already lies beyond
    // it, since the bounds always contain the last stored price and so hold a move rather than
    // reversing it. An edge exactly at the last stored price reports the edge.
    LastPrice,
}

// PER-CLASS configuration: one GuardParams set for all Independent yangs, one for all Native
// yangs (guard targets order-of-magnitude errors with class-appropriate margins).
// Adapter-side per-asset config shrinks to: PairSettings (Independent — epsilon and the price
// validity thresholds are global) and the reference PoolKey (Native); epsilon / required live
// observations / observation period are NativeAdapter contract constants, and the oracle-token
// special case is address-matched, not flagged.
#[derive(Copy, Drop, Debug, PartialEq, Serde)]
pub struct GuardParams {
    pub up_speed_limit: Ray, // speed band: per elapsed interval % increase
    pub down_speed_limit: Ray, // speed band: per stored price % decrease
    pub depth_band_ceiling: Ray, // depth band: % above the trailing-average memory
    pub depth_band_floor: Ray, // depth band: % below the memory
    pub minimum_depth_band_intervals: u64, // depth band: minimum intervals the trailing-average covers
    pub max_lookback_intervals: u64 // depth band: maximum number of intervals to lookback for price history
}

// Two slots instead of six, read on every guarded update: each slot holds two Ray fields and
// one interval count, as `low_ray + interval * 2^96` in its low 128 bits and `high_ray` above
// them. `set_params` bounds every Ray at 200% (< 2^91) and every interval at 672, well inside
// the widths; the Ray widths are asserted here too (an interval past 32 bits overflows the u128
// sum), so no value can spill into a neighbouring field
impl GuardParamsStorePacking of StorePacking<GuardParams, (felt252, felt252)> {
    fn pack(value: GuardParams) -> (felt252, felt252) {
        (
            pack_guard_params_slot(value.up_speed_limit, value.down_speed_limit, value.minimum_depth_band_intervals),
            pack_guard_params_slot(value.depth_band_ceiling, value.depth_band_floor, value.max_lookback_intervals),
        )
    }

    fn unpack(value: (felt252, felt252)) -> GuardParams {
        let (first, second): (felt252, felt252) = value;
        let (up_speed_limit, down_speed_limit, minimum_depth_band_intervals): (Ray, Ray, u64) =
            unpack_guard_params_slot(
            first,
        );
        let (depth_band_ceiling, depth_band_floor, max_lookback_intervals): (Ray, Ray, u64) = unpack_guard_params_slot(
            second,
        );

        GuardParams {
            up_speed_limit,
            down_speed_limit,
            depth_band_ceiling,
            depth_band_floor,
            minimum_depth_band_intervals,
            max_lookback_intervals,
        }
    }
}

fn pack_guard_params_slot(low_ray: Ray, high_ray: Ray, interval: u64) -> felt252 {
    let low_ray: u128 = low_ray.into();
    let high_ray: u128 = high_ray.into();
    assert(low_ray < TWO_POW_96_U128 && high_ray < TWO_POW_96_U128, 'GuardParams field too wide');

    let low: u128 = low_ray + interval.into() * TWO_POW_96_U128;
    low.into() + high_ray.into() * TWO_POW_128
}

fn unpack_guard_params_slot(slot: felt252) -> (Ray, Ray, u64) {
    let u256 { low, high }: u256 = slot.into();
    let (interval, low_ray): (u128, u128) = DivRem::div_rem(low, TWO_POW_96_U128.try_into().unwrap());

    (low_ray.into(), high.into(), interval.try_into().unwrap())
}

// Per-asset pinned reference market: the Ekubo pool the reference pool check reads (which
// must be distinct from every pool the oracle extension draws on), the minimum in-range
// liquidity it must show at each periodic observation to count as live, and the decimals of
// the pool's two tokens, read from the tokens once at configuration instead of at every fetch
#[derive(Copy, Drop, Debug, PartialEq, Serde)]
pub struct ReferencePool {
    pub pool_key: ekubo::PoolKey,
    pub minimum_liquidity: u128,
    pub token0_decimals: u8,
    pub token1_decimals: u8,
}

// Five slots instead of the derived eight, read on every fetch of the asset: the three addresses
// keep a slot each, the fee takes the low 128 bits of the fourth with the tick spacing (32 bits) and
// the two decimals above it, and the minimum liquidity takes the fifth. Ekubo caps the tick spacing
// at 354892, well inside its 32 bits, and the width is asserted here too, so no value can spill into
// a neighbouring field; slots never written read as token0 0, the unconfigured asset
impl ReferencePoolStorePacking of StorePacking<
    ReferencePool, (ContractAddress, ContractAddress, ContractAddress, felt252, u128),
> {
    fn pack(value: ReferencePool) -> (ContractAddress, ContractAddress, ContractAddress, felt252, u128) {
        let ReferencePool { pool_key, minimum_liquidity, token0_decimals, token1_decimals }: ReferencePool = value;
        let ekubo::PoolKey { token0, token1, fee, tick_spacing, extension }: ekubo::PoolKey = pool_key;
        assert(tick_spacing < TWO_POW_32_U128, 'ReferencePool field too wide');

        let tick_spacing_and_decimals: u128 = tick_spacing
            + token0_decimals.into() * TWO_POW_32_U128
            + token1_decimals.into() * TWO_POW_40_U128;
        (token0, token1, extension, fee.into() + tick_spacing_and_decimals.into() * TWO_POW_128, minimum_liquidity)
    }

    fn unpack(value: (ContractAddress, ContractAddress, ContractAddress, felt252, u128)) -> ReferencePool {
        let (
            token0, token1, extension, packed_fields, minimum_liquidity,
        ): (ContractAddress, ContractAddress, ContractAddress, felt252, u128) =
            value;
        let u256 { low: fee, high: tick_spacing_and_decimals }: u256 = packed_fields.into();
        let (decimals, tick_spacing): (u128, u128) = DivRem::div_rem(
            tick_spacing_and_decimals, TWO_POW_32_U128.try_into().unwrap(),
        );
        let (token1_decimals, token0_decimals): (u128, u128) = DivRem::div_rem(
            decimals, TWO_POW_8_U128.try_into().unwrap(),
        );

        ReferencePool {
            pool_key: ekubo::PoolKey { token0, token1, fee, tick_spacing, extension },
            minimum_liquidity,
            token0_decimals: token0_decimals.try_into().unwrap(),
            token1_decimals: token1_decimals.try_into().unwrap(),
        }
    }
}

#[derive(Copy, Drop, Debug, PartialEq, Serde)]
pub struct ReferencePoolState {
    pub consecutive_live_obs: u8,
    pub last_obs_ts: u64,
    pub was_degraded: bool // previous reference pool check outcome, for DegradedModeEntered/Exited edges
}

// Packed into u128 rather than felt252: the layout is 73 bits, and unpacking a u128 uses
// native u128 DivRem instead of a felt-to-u256 detour
impl ReferencePoolStateStorePacking of StorePacking<ReferencePoolState, u128> {
    fn pack(value: ReferencePoolState) -> u128 {
        let was_degraded: u128 = if value.was_degraded {
            TWO_POW_72_U128
        } else {
            0
        };
        value.last_obs_ts.into() + value.consecutive_live_obs.into() * TWO_POW_64_U128 + was_degraded
    }

    fn unpack(value: u128) -> ReferencePoolState {
        let (rest, last_obs_ts): (u128, u128) = DivRem::div_rem(value, TWO_POW_64_U128.try_into().unwrap());
        let (was_degraded, consecutive_live_obs): (u128, u128) = DivRem::div_rem(
            rest, TWO_POW_8_U128.try_into().unwrap(),
        );

        ReferencePoolState {
            consecutive_live_obs: consecutive_live_obs.try_into().unwrap(),
            last_obs_ts: last_obs_ts.try_into().unwrap(),
            was_degraded: was_degraded == 1,
        }
    }
}

// The Ekubo oracle adapter's cached median: the oracle token's median price across the quote tokens and the decimals
// of the quote token it is priced in, as selected from the extension's prices at `timestamp`
#[derive(Copy, Debug, Default, Drop, PartialEq)]
pub struct MedianOracleTokenPrice {
    pub timestamp: u64,
    pub price: u256,
    pub quote_decimals: u8,
}

// Two slots: the price's low limb, then a felt holding the price's high limb below its 128-bit boundary and the
// timestamp and quote decimals above it. Slots never written read as timestamp 0
impl MedianOracleTokenPriceStorePacking of StorePacking<MedianOracleTokenPrice, (u128, felt252)> {
    fn pack(value: MedianOracleTokenPrice) -> (u128, felt252) {
        let MedianOracleTokenPrice { timestamp, price, quote_decimals }: MedianOracleTokenPrice = value;
        let timestamp_and_quote_decimals: u128 = timestamp.into() + quote_decimals.into() * TWO_POW_64_U128;

        (price.low, price.high.into() + timestamp_and_quote_decimals.into() * TWO_POW_128)
    }

    fn unpack(value: (u128, felt252)) -> MedianOracleTokenPrice {
        let (price_low, packed): (u128, felt252) = value;
        let u256 { low: price_high, high: timestamp_and_quote_decimals }: u256 = packed.into();
        let (quote_decimals, timestamp): (u128, u128) = DivRem::div_rem(
            timestamp_and_quote_decimals, TWO_POW_64_U128.try_into().unwrap(),
        );

        MedianOracleTokenPrice {
            timestamp: timestamp.try_into().unwrap(),
            price: u256 { low: price_low, high: price_high },
            quote_decimals: quote_decimals.try_into().unwrap(),
        }
    }
}

pub mod ekubo {
    use starknet::ContractAddress;

    // Mirrors EkuboProtocol/starknet-contracts src/types/keys.cairo and pool_price.cairo
    // (field order matters for Serde ABI compatibility).
    #[derive(Copy, Drop, Debug, PartialEq, Serde, Hash)]
    pub struct PoolKey {
        pub token0: ContractAddress,
        pub token1: ContractAddress,
        pub fee: u128,
        pub tick_spacing: u128,
        pub extension: ContractAddress,
    }

    #[derive(Copy, Drop, Debug, PartialEq, Serde)]
    pub struct i129 {
        pub mag: u128,
        pub sign: bool,
    }

    #[derive(Copy, Drop, Debug, PartialEq, Serde)]
    pub struct PoolPrice {
        pub sqrt_ratio: u256, // token1/token0, Q64.128-style; < 2^192
        pub tick: i129,
    }
}
