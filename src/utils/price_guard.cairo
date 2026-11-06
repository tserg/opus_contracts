use opus::types::{ConsecutiveClamps, GuardParams, YangOracleClass};
use starknet::ContractAddress;

// The guard's public surface, embedded by its hosts (the Seer gates `set_guard_params` by role)
#[starknet::interface]
pub trait IPriceGuard<TContractState> {
    // getters
    fn get_guard_params(self: @TContractState, class: YangOracleClass) -> GuardParams;
    fn get_consecutive_clamps(self: @TContractState, yang: ContractAddress) -> ConsecutiveClamps;
    // setters
    fn set_guard_params(ref self: TContractState, class: YangOracleClass, params: GuardParams);
}

// Price guard: bounds every non-exempt oracle candidate price by two bands at once —
// (1) a speed band, a limit on the % change per-interval around the last stored Shrine price, and
// (2) a depth band, comprising a ceiling and a floor around a trailing-average price — with
// two-speed downside: a walking pace by default, and an accelerated pace.
// The bounds always contain the last stored price, so the guard can slow or stop a move but never
// reverse it. The depth band alone need not contain that price: its anchor is an average that
// moves every interval (a V-shaped recovery pinned at the ceiling leaves it behind, as does the
// first full-window average after a bookmark phase), and Exempt updates (Independent) and the
// opened accelerated floor (Native) store prices it never bounded.
#[starknet::component]
pub mod price_guard_component {
    use core::cmp::{max, min};
    use core::num::traits::{Pow, Zero};
    use opus::core::shrine::shrine::TIME_INTERVAL;
    use opus::interfaces::IShrine::{IShrineDispatcher, IShrineDispatcherTrait};
    use opus::types::{Bound, BoundDirective, ConsecutiveClamps, GuardParams, YangOracleClass};
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess, StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_block_timestamp};
    use wadray::{RAY_ONE, RAY_PERCENT, Ray, Wad};

    //
    // Constants
    //

    //
    // Speed band constants
    //

    // Lower bound for % change per-interval from the last stored price.
    // Below 5% per 30-min interval, a cap would clamp routine honest volatility of the loosest
    // listed assets
    pub const SPEED_LIMIT_LOWER_BOUND: u128 = 5 * RAY_PERCENT;

    // Upper bound for % change per-interval from the last stored price.
    pub const SPEED_LIMIT_UPPER_BOUND: u128 = 100 * RAY_PERCENT;

    // Maximum interval time gap from the last price update, as an elapsed-interval multiplier
    // of the speed limit
    pub const MAX_SPEED_BAND_INTERVALS: u64 = 48;

    // Cap on the doublings the `DownAccelerated` fast lane applies to the down step
    // (2^4 = 16x): with the Native speed limit of 25%, the third consecutive
    // accelerated clamp already prices a full collapse.
    pub const MAX_ACCELERATION_DOUBLINGS: u32 = 4;

    //
    // Depth band constants
    //

    // Lower bound for `depth_band_ceiling`, the fractional ceiling above the trailing-average
    // memory. Tighter than +25% would pin honest dissent-path rallies of volatile assets
    // to the ceiling.
    pub const DEPTH_BAND_CEILING_LOWER_BOUND: u128 = 25 * RAY_PERCENT;

    // Upper bound for `depth_band_ceiling`: at +200% (3x the trailing average) a 10x error is
    // still cut to less than a third of its claim; anything wider stops being
    // order-of-magnitude protection.
    pub const DEPTH_BAND_CEILING_UPPER_BOUND: u128 = 200 * RAY_PERCENT;

    // Lower bound for `depth_band_floor`, the static fractional floor below the memory.
    // A floor tighter than -50% would fight genuine crashes whenever sources disagree.
    pub const DEPTH_BAND_FLOOR_LOWER_BOUND: u128 = 50 * RAY_PERCENT;

    // Upper bound for `depth_band_floor`, capped at 95% so the floor never fully opens on the
    // `Standard` path; only the `DownAccelerated` fast lane (per-clamp doubling, capped at
    // 100%) may price to zero.
    pub const DEPTH_BAND_FLOOR_UPPER_BOUND: u128 = 95 * RAY_PERCENT;

    // Constraints on the minimum number of intervals used for the trailing average.
    pub const MIN_DEPTH_BAND_INTERVALS_LOWER_BOUND: u64 = 48; // 1 day
    pub const MIN_DEPTH_BAND_INTERVALS_UPPER_BOUND: u64 = 14 * 48; // 14 days

    // Maximum number of intervals to scan backwards for price history.
    // Bounds worst-case gas after keeper outages; when the scan exhausts the cap,
    // the memory falls back to the bookmark (last stored price) instead of reverting.
    pub const MAX_LOOKBACK_INTERVALS: u64 = 96;

    //
    // Storage
    //

    #[storage]
    pub struct Storage {
        // One parameter set per class — the class set is closed
        independent_params: GuardParams,
        native_params: GuardParams,
        // The latest clamp streak per yang (kind and count, holds included), ended by an accepted
        // candidate or a clamp of another kind; the `DownAccelerated` count sets the acceleration
        // multiplier
        consecutive_clamps: Map<ContractAddress, ConsecutiveClamps>,
    }

    //
    // Events
    //

    #[event]
    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub enum Event {
        CandidateBounded: CandidateBounded,
        GuardParamsUpdated: GuardParamsUpdated,
    }

    // Emitted whenever the stored price differs from the candidate; `bound` names the value
    // stored instead and `consecutive_clamps` the streak this clamp extends or starts. A hold
    // at the last stored price counts as a consecutive clamp, so a `DownAccelerated` fall held
    // under a stale floor arms the acceleration that reopens the floor on the next update.
    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct CandidateBounded {
        #[key]
        pub yang: ContractAddress,
        pub candidate: Wad,
        pub bounded: Wad,
        pub trailing_avg_price: Wad,
        pub bound: Bound,
        pub consecutive_clamps: ConsecutiveClamps,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct GuardParamsUpdated {
        #[key]
        pub class: YangOracleClass,
        pub params: GuardParams,
    }

    //
    // Internal functions
    //

    #[generate_trait]
    pub impl PriceGuardHelpers<
        TContractState, +HasComponent<TContractState>,
    > of PriceGuardHelpersTrait<TContractState> {
        fn get_params(self: @ComponentState<TContractState>, class: YangOracleClass) -> GuardParams {
            match class {
                YangOracleClass::None => core::panic_with_felt252('PG: Invalid class'),
                YangOracleClass::Independent => self.independent_params.read(),
                YangOracleClass::Native => self.native_params.read(),
            }
        }

        fn get_consecutive_clamps(self: @ComponentState<TContractState>, yang: ContractAddress) -> ConsecutiveClamps {
            self.consecutive_clamps.read(yang)
        }

        fn set_params(ref self: ComponentState<TContractState>, class: YangOracleClass, params: GuardParams) {
            assert(
                SPEED_LIMIT_LOWER_BOUND <= params.up_speed_limit.into()
                    && params.up_speed_limit.into() <= SPEED_LIMIT_UPPER_BOUND,
                'PG: Param out of bounds',
            );
            assert(
                SPEED_LIMIT_LOWER_BOUND <= params.down_speed_limit.into()
                    && params.down_speed_limit.into() <= SPEED_LIMIT_UPPER_BOUND,
                'PG: Param out of bounds',
            );
            assert(
                DEPTH_BAND_CEILING_LOWER_BOUND <= params.depth_band_ceiling.into()
                    && params.depth_band_ceiling.into() <= DEPTH_BAND_CEILING_UPPER_BOUND,
                'PG: Param out of bounds',
            );
            assert(
                DEPTH_BAND_FLOOR_LOWER_BOUND <= params.depth_band_floor.into()
                    && params.depth_band_floor.into() <= DEPTH_BAND_FLOOR_UPPER_BOUND,
                'PG: Param out of bounds',
            );
            assert(
                MIN_DEPTH_BAND_INTERVALS_LOWER_BOUND <= params.minimum_depth_band_intervals
                    && params.minimum_depth_band_intervals <= MIN_DEPTH_BAND_INTERVALS_UPPER_BOUND,
                'PG: Param out of bounds',
            );
            assert(
                params.max_lookback_intervals.is_non_zero() && params.max_lookback_intervals <= MAX_LOOKBACK_INTERVALS,
                'PG: Param out of bounds',
            );

            match class {
                YangOracleClass::None => core::panic_with_felt252('PG: Invalid class'),
                YangOracleClass::Independent => self.independent_params.write(params),
                YangOracleClass::Native => self.native_params.write(params),
            }

            self.emit(GuardParamsUpdated { class, params });
        }

        // Ends the clamp streak; the Seer calls this on the Exempt path, which bypasses `bound`
        fn reset_consecutive_clamps(ref self: ComponentState<TContractState>, yang: ContractAddress) {
            self.consecutive_clamps.write(yang, ConsecutiveClamps::None);
        }

        // Bounds `candidate` for `yang` under `directive`, using the parameter set of `class`
        // and the price history of `shrine`. Returns the price to store.
        fn bound(
            ref self: ComponentState<TContractState>,
            yang: ContractAddress,
            candidate: Wad,
            directive: BoundDirective,
            class: YangOracleClass,
            shrine: IShrineDispatcher,
        ) -> Wad {
            let params: GuardParams = self.get_params(class);

            let (last_price, cumulative_last, interval_last) = shrine.get_current_yang_price(yang);
            let interval_now: u64 = get_block_timestamp() / TIME_INTERVAL;
            // Interval idempotence: once a guarded price is stored for an interval, further
            // guarded updates in the same interval hold it (no event or counter writes), so
            // repeated calls can neither stack the speed band's per-interval caps nor escalate
            // the acceleration. Same-interval repricing of genuine state changes (e.g. the gate
            // rebase after a redistribution) rides the Exempt path, which bypasses `bound`.
            if interval_last == interval_now {
                return last_price;
            }
            let n: u64 = min(interval_now - interval_last, MAX_SPEED_BAND_INTERVALS);

            // Memory: trailing average of Shrine's cumulative price, with a linear lookback for
            // a populated history slot at `now - max_lookback_intervals`, falling back to the
            // bookmark (the last stored price).
            // `interval_now >= minimum_depth_band_intervals + max_lookback_intervals` is assumed.
            let mut trailing_avg_price: Wad = last_price;
            let target: u64 = interval_now - params.minimum_depth_band_intervals;
            if interval_last > target {
                let stop: u64 = target - params.max_lookback_intervals;
                let mut i: u64 = target;
                loop {
                    let (tail_price, cumulative_tail) = shrine.get_yang_price(yang, i);
                    if tail_price.is_non_zero() {
                        let num_intervals: u128 = (interval_last - i).into();
                        trailing_avg_price = ((cumulative_last - cumulative_tail).into() / num_intervals).into();
                        break;
                    }
                    if i == stop {
                        break;
                    }
                    i -= 1;
                }
            }

            // Upper bound: the speed band's edge, the depth band's ceiling, or the last price
            let max_pct_increase: Ray = params.up_speed_limit * (n.into() * RAY_ONE).into();
            let upper_speed_band: Wad = last_price + wadray::rmul_rw(max_pct_increase, last_price);
            let upper_depth_band: Wad = wadray::rmul_rw(RAY_ONE.into() + params.depth_band_ceiling, trailing_avg_price);
            let upper: Wad = if directive == BoundDirective::UpFrozen {
                last_price
            } else {
                // A ceiling below the last stored price holds the price rather than pulling it down
                max(min(upper_speed_band, upper_depth_band), last_price)
            };

            // Lower bound — two speeds: walking pace by default; under `DownAccelerated`,
            // consecutive accelerated down-clamps double the effective down step (the acceleration)
            let streak: ConsecutiveClamps = self.consecutive_clamps.read(yang);
            let accelerated_clamps_prior: u32 = match streak {
                ConsecutiveClamps::DownAccelerated(count) => count,
                _ => 0,
            };
            let acceleration_doublings: u32 = if directive == BoundDirective::DownAccelerated {
                min(accelerated_clamps_prior, MAX_ACCELERATION_DOUBLINGS)
            } else {
                0
            };
            let acceleration_multiplier: Ray = (2_u128.pow(acceleration_doublings) * RAY_ONE).into();
            let max_pct_decrease: Ray = min(
                params.down_speed_limit * acceleration_multiplier * (n.into() * RAY_ONE).into(), RAY_ONE.into(),
            );
            let depth_band_floor: Ray = if directive == BoundDirective::DownAccelerated {
                min(params.depth_band_floor * acceleration_multiplier, RAY_ONE.into())
            } else {
                params.depth_band_floor
            };
            let lower_speed_band: Wad = last_price - min(wadray::rmul_rw(max_pct_decrease, last_price), last_price);
            let lower_depth_band: Wad = min(
                wadray::rmul_rw(RAY_ONE.into() - depth_band_floor, trailing_avg_price), trailing_avg_price,
            );
            // A floor above the last stored price holds the price rather than pushing it up
            let lower: Wad = min(max(lower_speed_band, lower_depth_band), last_price);

            if candidate > upper {
                let final_price: Wad = upper;

                let consecutive_clamps: ConsecutiveClamps = match streak {
                    ConsecutiveClamps::Up(count) => ConsecutiveClamps::Up(count + 1),
                    _ => ConsecutiveClamps::Up(1),
                };
                self.consecutive_clamps.write(yang, consecutive_clamps);

                let bound: Bound = if directive == BoundDirective::UpFrozen || upper_depth_band < last_price {
                    Bound::LastPrice
                } else if upper_depth_band <= upper_speed_band {
                    Bound::DepthBandEdge
                } else {
                    Bound::SpeedBandEdge
                };

                self
                    .emit(
                        CandidateBounded {
                            yang, candidate, bounded: final_price, trailing_avg_price, bound, consecutive_clamps,
                        },
                    );

                final_price
            } else if candidate < lower {
                let final_price: Wad = lower;

                let consecutive_clamps: ConsecutiveClamps = if directive == BoundDirective::DownAccelerated {
                    ConsecutiveClamps::DownAccelerated(accelerated_clamps_prior + 1)
                } else {
                    match streak {
                        ConsecutiveClamps::Down(count) => ConsecutiveClamps::Down(count + 1),
                        _ => ConsecutiveClamps::Down(1),
                    }
                };
                self.consecutive_clamps.write(yang, consecutive_clamps);

                let bound: Bound = if lower_depth_band > last_price {
                    Bound::LastPrice
                } else if lower_depth_band >= lower_speed_band {
                    Bound::DepthBandEdge
                } else {
                    Bound::SpeedBandEdge
                };

                self
                    .emit(
                        CandidateBounded {
                            yang, candidate, bounded: final_price, trailing_avg_price, bound, consecutive_clamps,
                        },
                    );

                final_price
            } else {
                self.reset_consecutive_clamps(yang);

                candidate
            }
        }
    }
}
