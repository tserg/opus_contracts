use opus::types::{ConsecutiveClamps, GuardParams, YangAdapterClass};
use starknet::ContractAddress;

#[starknet::interface]
pub trait IPriceGuard<TContractState> {
    // getters
    fn get_guard_params(self: @TContractState, class: YangAdapterClass) -> GuardParams;
    fn get_consecutive_clamps(self: @TContractState, yang: ContractAddress) -> ConsecutiveClamps;
    // setters
    fn set_guard_params(ref self: TContractState, class: YangAdapterClass, params: GuardParams);
}

// Price guard: bounds every non-exempt oracle candidate price by two bands at once —
// (1) a speed band, a limit on the % change around the last stored Shrine price, per elapsed
//     interval upward and per stored price downward, and
// (2) a depth band, comprising a ceiling and a floor around a trailing-average price — with
//     two-speed downside: a walking pace by default, and an accelerated pace once the yang's TWAP
//     has fallen a down step below the trailing average.
// The guard can slow or stop a move but never reverse it.
#[starknet::component]
pub mod price_guard_component {
    use core::cmp::{max, min};
    use core::num::traits::Zero;
    use opus::core::shrine::shrine::TIME_INTERVAL;
    use opus::interfaces::IShrine::{IShrineDispatcher, IShrineDispatcherTrait};
    use opus::types::{
        Bound, BoundDirective, ConsecutiveClamps, DownAcceleratedPause, GuardParams, UpFrozenBound, YangAdapterClass,
    };
    use opus::utils::math::{saturating_scale_wad_by_ratio, scale_wad_by_ratio};
    use starknet::ContractAddress;
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};
    use wadray::{RAY_ONE, RAY_PERCENT, Ray, Wad};

    //
    // Constants
    //

    //
    // Speed band constants
    //

    // Lower bound for the speed band's % change from the last stored price — per elapsed
    // interval upward, per stored price downward. Below 5% per 30-min interval, a cap would
    // clamp routine honest volatility of the loosest listed assets
    pub const SPEED_LIMIT_LOWER_BOUND: u128 = 5 * RAY_PERCENT;

    // Upper bound for the speed band's % change from the last stored price — per elapsed
    // interval upward, per stored price downward
    pub const SPEED_LIMIT_UPPER_BOUND: u128 = 100 * RAY_PERCENT;

    // Maximum interval time gap from the last price update, as a multiplier applied to the up
    // speed limit
    pub const MAX_SPEED_BAND_INTERVALS: u64 = 48;

    // Cap on the doublings the `DownAccelerated` fast lane applies to the down step
    // (2^4 = 16x); the multiplier lookup in `bound` covers exactly 0..=4
    pub const MAX_ACCELERATION_DOUBLINGS: u32 = 4;

    // A disputed down-clamp (under `Standard` or `UpFrozen`) pauses a `DownAccelerated` streak, and the next
    // confirmed clamp resumes it: the sender of an update controls the reference pool read, so ending the streak
    // instead would let one forced divergent read reset a genuine collapse's acceleration. This many disputed
    // clamps in a row end the streak, so the acceleration does not survive a long dispute
    pub const DISPUTED_CLAMPS_ENDING_ACCELERATION: u32 = 3;

    //
    // Depth band constants
    //

    // Lower and upper bounds for the floor and ceiling of the depth band, as a
    // percentage of the trailing average price.

    // Floor: 50% - 95% of trailing average price
    // - Tighter than 50% would fight genuine crashes whenever sources disagree.
    // - Capped at 95% so the floor never fully opens on the `Standard` path;
    //   only the `DownAccelerated` fast lane (per-clamp doubling, capped at
    //   100%) may price to zero.
    pub const DEPTH_BAND_FLOOR_LOWER_BOUND: u128 = 50 * RAY_PERCENT;
    pub const DEPTH_BAND_FLOOR_UPPER_BOUND: u128 = 95 * RAY_PERCENT;

    // Ceiling: 25% - 200% of trailing average price
    // - Tighter than +25% would pin honest dissenting pumps of volatile assets to the ceiling.
    // - Capped at +200% so a 10x error is still reduced to less than a third;
    //   anything wider stops being order-of-magnitude protection.
    pub const DEPTH_BAND_CEILING_LOWER_BOUND: u128 = 25 * RAY_PERCENT;
    pub const DEPTH_BAND_CEILING_UPPER_BOUND: u128 = 200 * RAY_PERCENT;

    // Constraints on the minimum number of intervals used for the trailing average.
    pub const MINIMUM_DEPTH_BAND_INTERVALS_LOWER_BOUND: u64 = 48; // 1 day
    pub const MINIMUM_DEPTH_BAND_INTERVALS_UPPER_BOUND: u64 = 14 * 48; // 14 days

    // Maximum number of intervals to scan backwards for price history.
    // Bounds worst-case gas after keeper outages; when the scan exhausts this value, the last
    // stored price stands in for the trailing average and rises are held instead of reverting.
    pub const MAX_LOOKBACK_INTERVALS: u64 = 96;

    //
    // Storage
    //

    #[storage]
    pub struct Storage {
        // Mapping of oracle adapter class to its guard parameters
        params: Map<YangAdapterClass, GuardParams>,
        // The latest clamp streak per yang (kind and count, holds included), ended by an accepted
        // candidate or a clamp of another kind, except that disputed down-clamps pause an
        // accelerated streak; the accelerated count sets the acceleration multiplier
        consecutive_clamps: Map<ContractAddress, ConsecutiveClamps>,
        // The latest price bounded under `UpFrozen` per yang, with the state it was bounded from
        up_frozen_bounds: Map<ContractAddress, UpFrozenBound>,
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

    // Emitted whenever the stored price differs from the candidate; `final` names the value
    // stored instead and `consecutive_clamps` the streak this clamp extends or starts. A hold
    // at the last stored price counts as a consecutive clamp, so a `DownAccelerated` fall held
    // under a stale floor arms the acceleration that reopens the floor on the next update whose
    // TWAP has fallen too.
    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct CandidateBounded {
        #[key]
        pub yang: ContractAddress,
        pub candidate: Wad,
        pub final: Wad,
        pub trailing_average: Wad,
        pub bound: Bound,
        pub consecutive_clamps: ConsecutiveClamps,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct GuardParamsUpdated {
        #[key]
        pub class: YangAdapterClass,
        pub params: GuardParams,
    }

    //
    // Internal functions
    //

    #[generate_trait]
    pub impl PriceGuardHelpers<
        TContractState, +HasComponent<TContractState>,
    > of PriceGuardHelpersTrait<TContractState> {
        fn get_params(self: @ComponentState<TContractState>, class: YangAdapterClass) -> GuardParams {
            assert(class != YangAdapterClass::None, 'PG: Invalid class');

            self.params.read(class)
        }

        fn get_consecutive_clamps(self: @ComponentState<TContractState>, yang: ContractAddress) -> ConsecutiveClamps {
            self.consecutive_clamps.read(yang)
        }

        fn set_params(ref self: ComponentState<TContractState>, class: YangAdapterClass, params: GuardParams) {
            assert(class != YangAdapterClass::None, 'PG: Invalid class');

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
                MINIMUM_DEPTH_BAND_INTERVALS_LOWER_BOUND <= params.minimum_depth_band_intervals
                    && params.minimum_depth_band_intervals <= MINIMUM_DEPTH_BAND_INTERVALS_UPPER_BOUND,
                'PG: Param out of bounds',
            );
            assert(
                params.max_lookback_intervals.is_non_zero() && params.max_lookback_intervals <= MAX_LOOKBACK_INTERVALS,
                'PG: Param out of bounds',
            );

            self.params.write(class, params);

            self.emit(GuardParamsUpdated { class, params });
        }

        // Ends the clamp streak; the Seer calls this on the Exempt path, which bypasses `bound`
        fn reset_consecutive_clamps(ref self: ComponentState<TContractState>, yang: ContractAddress) {
            self.consecutive_clamps.write(yang, ConsecutiveClamps::None);
        }

        // Bounds `candidate` for `yang` under `directive`, using the parameter set of `class`, the
        // block timestamp `now` and the price history of `shrine`. `twap_candidate` is the yang's
        // price at the asset's TWAP, which a `DownAccelerated` fall waits for before it accelerates.
        // Returns the price to store.
        fn bound(
            ref self: ComponentState<TContractState>,
            shrine: IShrineDispatcher,
            yang: ContractAddress,
            candidate: Wad,
            twap_candidate: Wad,
            directive: BoundDirective,
            class: YangAdapterClass,
            now: u64,
        ) -> Wad {
            let (last_price, cumulative_last, interval_last): (Wad, Wad, u64) = shrine.get_current_yang_price(yang);
            let interval_now: u64 = now / TIME_INTERVAL;

            // Interval idempotence: once a guarded price is stored for an interval, further
            // guarded updates in the same interval hold it (no event or counter writes), so
            // repeated calls can neither stack the speed band's per-interval caps nor escalate
            // the acceleration. The Seer scales the held price by the gate rebase of a
            // redistribution, and same-interval repricing on the Exempt path bypasses `bound`.
            //
            // A fall is held like any other price: the step that a dip of an asset's spot window
            // took stands for its interval, whether a forced agreement confirmed it
            // (`DownAccelerated`) or an Independent yang's Ekubo leg priced it alone (`UpFrozen`).
            // This is accepted, not overlooked (`bound_from`, at the lower bound).
            if interval_last == interval_now {
                if directive != BoundDirective::DownAccelerated {
                    return last_price;
                }

                // A frozen price is the exception: the sender of an update controls the reference
                // pool check, so a Native yang's price bounded under `UpFrozen` is held only against
                // unconfirmed updates, and the first `DownAccelerated` update in its interval
                // replaces it. The Shrine accepts a zero price, and the scale of a zero price is
                // undefined: the last price is held then, as it is when no frozen price is on record
                let up_frozen_bound: UpFrozenBound = self.up_frozen_bounds.read(yang);
                if up_frozen_bound.interval != interval_now || up_frozen_bound.price.is_zero() || last_price.is_zero() {
                    return last_price;
                }

                // The frozen price is replaced once, and the replacement continues the clamp streak
                // that the frozen price was bounded from
                self.up_frozen_bounds.write(yang, Default::default());
                self.consecutive_clamps.write(yang, up_frozen_bound.consecutive_clamps);

                // Replacing the frozen price: the candidate is bounded from the price before the
                // frozen one, as if this update had been the interval's first. The last price is the
                // frozen one scaled by every rebase that the Seer has carried on it since, which the
                // price before it predates, so the candidate is bounded at the frozen price's scale
                // and the result is scaled back
                let candidate_before_rebases: Wad = scale_wad_by_ratio(candidate, up_frozen_bound.price, last_price);
                let twap_candidate_before_rebases: Wad = saturating_scale_wad_by_ratio(
                    twap_candidate, up_frozen_bound.price, last_price,
                );
                let (price_before_frozen, cumulative_before_frozen): (Wad, Wad) = shrine
                    .get_yang_price(yang, up_frozen_bound.last_interval);
                let bounded: Wad = self
                    .bound_from(
                        shrine,
                        yang,
                        candidate_before_rebases,
                        twap_candidate_before_rebases,
                        directive,
                        class,
                        interval_now,
                        price_before_frozen,
                        cumulative_before_frozen,
                        up_frozen_bound.last_interval,
                    );

                return scale_wad_by_ratio(bounded, last_price, up_frozen_bound.price);
            }

            // A Native yang's first update of an interval under `UpFrozen`: the candidate is bounded
            // from the last price, and the result is kept with the state it was bounded from, the
            // last price's interval and the clamp streak. Only a Native yang's update can confirm
            // (`DownAccelerated`), so only its frozen price can be replaced
            if directive == BoundDirective::UpFrozen && class == YangAdapterClass::Native {
                let consecutive_clamps: ConsecutiveClamps = self.consecutive_clamps.read(yang);
                let frozen_price: Wad = self
                    .bound_from(
                        shrine,
                        yang,
                        candidate,
                        twap_candidate,
                        directive,
                        class,
                        interval_now,
                        last_price,
                        cumulative_last,
                        interval_last,
                    );

                self
                    .up_frozen_bounds
                    .write(
                        yang,
                        UpFrozenBound {
                            interval: interval_now,
                            last_interval: interval_last,
                            price: frozen_price,
                            consecutive_clamps,
                        },
                    );

                return frozen_price;
            }

            // Any other first update of an interval: the candidate is bounded from the last price
            self
                .bound_from(
                    shrine,
                    yang,
                    candidate,
                    twap_candidate,
                    directive,
                    class,
                    interval_now,
                    last_price,
                    cumulative_last,
                    interval_last,
                )
        }
    }

    // The band arithmetic behind every case of `bound`, kept private: `bound` owns interval
    // idempotence, which `bound_from` assumes
    #[generate_trait]
    impl PriceGuardInternalFunctions<
        TContractState, +HasComponent<TContractState>,
    > of PriceGuardInternalFunctionsTrait<TContractState> {
        // Bounds `candidate` by the bands around `last_price`, the stored price it moves from, with
        // Shrine's cumulative price `cumulative_last` for its interval `interval_last`
        fn bound_from(
            ref self: ComponentState<TContractState>,
            shrine: IShrineDispatcher,
            yang: ContractAddress,
            candidate: Wad,
            twap_candidate: Wad,
            directive: BoundDirective,
            class: YangAdapterClass,
            interval_now: u64,
            last_price: Wad,
            cumulative_last: Wad,
            interval_last: u64,
        ) -> Wad {
            // The band always contains the last stored price, so a repeat of it is accepted
            // without reading the parameters or the history
            if candidate == last_price {
                self.reset_consecutive_clamps(yang);

                return candidate;
            }

            let params: GuardParams = self.get_params(class);

            // Trailing average of Shrine's cumulative price, with a linear lookback from
            // `now - minimum_depth_band_intervals` of at most `max_lookback_intervals` for a populated
            // history slot. `interval_now >= minimum_depth_band_intervals + max_lookback_intervals` is assumed.
            // A window holding no stored price averages to the last one, which the Shrine fills it with. A
            // lookback that finds no slot leaves no average: the last stored price stands in for it, and
            // rises are held, since a ceiling re-centred on every stored price would let them compound.
            //
            // Without an average a guarded price can only fall: falls still walk, and the floor, re-centred on every
            // stored price as the ceiling would be, does not bind them. This is accepted, not overlooked. A new yang
            // has no average for its first `minimum_depth_band_intervals`, and is assumed closed to deposits until
            // then: its listing keeps the Sentinel's `yang_asset_max` at the seed deposit. A yang that goes longer
            // than the lookback without a stored price, whether the keeper stopped or only its own updates were
            // missed, has none while the window's start lies in that gap past the lookback's reach: over two days
            // without one at a lookback of `MAX_LOOKBACK_INTERVALS`. A stand-in kept in storage would bound the falls
            // and let a dip recover, for a slot per yang read at every such update
            let target: u64 = interval_now - params.minimum_depth_band_intervals;
            let (trailing_average, has_trailing_average): (Wad, bool) = if interval_last > target {
                let stop: u64 = target - params.max_lookback_intervals;
                let mut i: u64 = target;
                loop {
                    let (tail_price, cumulative_tail): (Wad, Wad) = shrine.get_yang_price(yang, i);
                    if tail_price.is_non_zero() {
                        let num_intervals: u128 = (interval_last - i).into();
                        break (((cumulative_last - cumulative_tail).into() / num_intervals).into(), true);
                    }
                    if i == stop {
                        break (last_price, false);
                    }
                    i -= 1;
                }
            } else {
                (last_price, true)
            };

            // A rising candidate can meet only the upper bound and a falling one only the lower,
            // since the band always contains the last stored price.
            if candidate > last_price {
                // Upper bound: the speed band's edge, the depth band's ceiling, or the last price. A rise
                // may make up the intervals elapsed since the last stored price
                let n: u64 = min(interval_now - interval_last, MAX_SPEED_BAND_INTERVALS);
                let max_pct_increase: Ray = params.up_speed_limit * (n.into() * RAY_ONE).into();
                let upper_speed_band: Wad = last_price + wadray::rmul_rw(max_pct_increase, last_price);
                let upper_depth_band: Wad = wadray::rmul_rw(
                    RAY_ONE.into() + params.depth_band_ceiling, trailing_average,
                );
                let upper: Wad = if directive == BoundDirective::UpFrozen || !has_trailing_average {
                    // Degraded venues, and a guard with no trailing average, cannot push the price up
                    last_price
                } else {
                    // A ceiling below the last stored price holds the price rather than pulling it down
                    max(min(upper_speed_band, upper_depth_band), last_price)
                };

                if candidate > upper {
                    let consecutive_clamps: ConsecutiveClamps = match self.consecutive_clamps.read(yang) {
                        ConsecutiveClamps::Up(count) => ConsecutiveClamps::Up(count + 1),
                        _ => ConsecutiveClamps::Up(1),
                    };
                    self.consecutive_clamps.write(yang, consecutive_clamps);

                    let bound: Bound = if directive == BoundDirective::UpFrozen
                        || !has_trailing_average
                        || upper_depth_band < last_price {
                        Bound::LastPrice
                    } else if upper_depth_band <= upper_speed_band {
                        Bound::DepthBandEdge
                    } else {
                        Bound::SpeedBandEdge
                    };

                    self
                        .emit(
                            CandidateBounded {
                                yang, candidate, final: upper, trailing_average, bound, consecutive_clamps,
                            },
                        );

                    return upper;
                }
            } else {
                // Lower bound — two speeds: walking pace by default; under `DownAccelerated`,
                // accelerated down-clamps double the effective down step (the acceleration). A
                // paused streak keeps its accelerated count for the next confirmed clamp.
                //
                // A candidate that Ekubo prices by itself falls with its asset's spot window alone: a
                // Native yang's, whose agreement the sender of an update can force, and an Independent
                // yang's while its Pragma reading is invalid. A dip of that window therefore takes one
                // down step per stored price, down to the depth band's floor. This is accepted, not
                // overlooked: a first step that waited for the TWAP would hold a genuine fall back as
                // well, and collateral value is inflated for the period that the bounded price takes
                // to catch up to the true price
                let streak: ConsecutiveClamps = self.consecutive_clamps.read(yang);
                let (accelerated_clamps_prior, disputed_clamps_prior): (u32, u32) = match streak {
                    ConsecutiveClamps::DownAccelerated(count) => (count, 0),
                    ConsecutiveClamps::DownAcceleratedPaused(pause) => (
                        pause.accelerated_clamps, pause.disputed_clamps,
                    ),
                    _ => (0, 0),
                };

                let (acceleration_multiplier, is_accelerated): (u128, bool) = match directive {
                    BoundDirective::DownAccelerated => {
                        if accelerated_clamps_prior.is_zero() {
                            // Nothing to double yet, so the TWAP is not compared
                            (1, false)
                        } else {
                            // The sender of an update can move the reference pool around its read, and the
                            // candidate falls with the spot window alone, so a fall accelerates only once the
                            // yang's TWAP has fallen a down step below the trailing average. Until then each clamp
                            // walks and still counts toward the acceleration, so a collapse takes, as soon as its
                            // TWAP falls, the step that its whole streak has earned.
                            //
                            // The threshold hangs off the trailing average, not off the step it opens, so a
                            // genuine fall of more than a down step leaves the gate open until the average has
                            // followed the TWAP down, and a dip of the spot window in that time accelerates as
                            // a collapse does. The streak that arms it lapses neither with time nor with a
                            // change of the yang's class. Both are accepted for the reason given at the lower
                            // bound above: a step bounded by the TWAP, or a streak that lapsed, would hold a
                            // genuine collapse back as well
                            let twap_threshold: Wad = trailing_average
                                - wadray::rmul_rw(params.down_speed_limit, trailing_average);
                            let is_accelerated: bool = twap_candidate < twap_threshold;
                            let acceleration_doublings: u32 = if is_accelerated {
                                min(accelerated_clamps_prior, MAX_ACCELERATION_DOUBLINGS)
                            } else {
                                0
                            };

                            // 2^acceleration_doublings by lookup; `pow` costs more than the whole table
                            let acceleration_multiplier: u128 = match acceleration_doublings {
                                0 => 1,
                                1 => 2,
                                2 => 4,
                                3 => 8,
                                4 => 16,
                                _ => core::panic_with_felt252('PG: Doublings out of range'),
                            };

                            (acceleration_multiplier, is_accelerated)
                        }
                    },
                    _ => (1, false),
                };
                // The down step is per stored price rather than per elapsed interval: a quiet stretch
                // cannot hand one update the depth band's floor, and every step of a fall is a stored price
                let max_pct_decrease: Ray = min(
                    params.down_speed_limit * (acceleration_multiplier * RAY_ONE).into(), RAY_ONE.into(),
                );
                let depth_band_floor: Ray = if is_accelerated {
                    min(params.depth_band_floor * (acceleration_multiplier * RAY_ONE).into(), RAY_ONE.into())
                } else {
                    params.depth_band_floor
                };
                let lower_speed_band: Wad = last_price - wadray::rmul_rw(max_pct_decrease, last_price);
                let lower_depth_band: Wad = wadray::rmul_rw(RAY_ONE.into() - depth_band_floor, trailing_average);
                // A floor above the last stored price holds the price rather than pushing it up
                let lower: Wad = min(max(lower_speed_band, lower_depth_band), last_price);

                if candidate < lower {
                    let consecutive_clamps: ConsecutiveClamps = if directive == BoundDirective::DownAccelerated {
                        ConsecutiveClamps::DownAccelerated(accelerated_clamps_prior + 1)
                    } else {
                        // A disputed clamp pauses an accelerated streak until the one that reaches
                        // the limit ends it; the walking-pace streak then counts the whole row
                        let disputed_clamps: u32 = disputed_clamps_prior + 1;
                        if accelerated_clamps_prior.is_non_zero()
                            && disputed_clamps < DISPUTED_CLAMPS_ENDING_ACCELERATION {
                            ConsecutiveClamps::DownAcceleratedPaused(
                                DownAcceleratedPause { accelerated_clamps: accelerated_clamps_prior, disputed_clamps },
                            )
                        } else {
                            match streak {
                                ConsecutiveClamps::Down(count) => ConsecutiveClamps::Down(count + 1),
                                _ => ConsecutiveClamps::Down(disputed_clamps),
                            }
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
                                yang, candidate, final: lower, trailing_average, bound, consecutive_clamps,
                            },
                        );

                    return lower;
                }
            }

            self.reset_consecutive_clamps(yang);

            candidate
        }
    }
}
