// Price guard: bounds every non-exempt oracle candidate price by
// (1) per-interval rate-of-change caps anchored to the last stored Shrine price, and
// (2) a corridor anchored to a trailing-average "memory" of the stored price history,
// with a two-speed downside: a walking pace under dissent, and a doubling trapdoor
// under source-confirmed collapses.
//
// The guard is a component embedded by its host (the Seer); the host gates access
// and passes in the Shrine used for price history.
#[starknet::component]
pub mod price_guard_component {
    use core::cmp::{max, min};
    use core::num::traits::{Pow, Zero};
    use opus::core::shrine::shrine::TIME_INTERVAL;
    use opus::interfaces::IShrine::{IShrineDispatcher, IShrineDispatcherTrait};
    use opus::types::{ClampDirection, ClampTrigger, Directive, GuardParams, YangOracleClass};
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess, StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_block_timestamp};
    use wadray::{RAY_ONE, RAY_PERCENT, Ray, Wad};

    //
    // Constants
    //
    // Sanity ranges enforced on every per-class `GuardParams` update; they bound
    // governance input, not behavior.
    //

    // Lower bound for `up_rate_of_change_cap`/`down_rate_of_change_cap`, the per-interval
    // rate-of-change caps applied to the last stored price. Below 5% per 30-min interval,
    // a cap would clamp routine honest volatility of the loosest listed assets and turn
    // the guard into a tracking bottleneck.
    pub const RATE_OF_CHANGE_CAP_LOWER_BOUND: u128 = 5 * RAY_PERCENT;
    // Upper bound for the rate-of-change caps: 100% per interval means "at most a doubling
    // (up) or a full drawdown (down) per 30 minutes" — beyond that the cap no longer bounds
    // anything.
    pub const RATE_OF_CHANGE_CAP_UPPER_BOUND: u128 = 100 * RAY_PERCENT;
    // Lower bound for `corridor_ceiling`, the fractional ceiling above the trailing-average
    // memory. Tighter than +25% would pin honest dissent-path rallies of volatile assets
    // to the ceiling.
    pub const CORRIDOR_CEILING_LOWER_BOUND: u128 = 25 * RAY_PERCENT;
    // Upper bound for `corridor_ceiling`: at +200% (3x the trailing average) a 10x error is
    // still cut to less than a third of its claim; anything wider stops being
    // order-of-magnitude protection.
    pub const CORRIDOR_CEILING_UPPER_BOUND: u128 = 200 * RAY_PERCENT;
    // Lower bound for `corridor_floor`, the static fractional floor below the memory.
    // A floor tighter than -50% would fight genuine crashes whenever a witness dissents.
    pub const CORRIDOR_FLOOR_LOWER_BOUND: u128 = 50 * RAY_PERCENT;
    // Upper bound for `corridor_floor`, capped at 95% so the dissent-path floor never fully
    // opens; only the confirmed fast lane (trapdoor doubling, capped at 100%) may price
    // to zero.
    pub const CORRIDOR_FLOOR_UPPER_BOUND: u128 = 95 * RAY_PERCENT;
    // Bounds for `window`, the trailing-average span in 30-min Shrine intervals:
    // 48 = 1 day (short enough that catch-up drift tracks genuine repricings in days),
    // 672 = 14 days (long enough memory without freezing genuine regime moves for weeks).
    pub const WINDOW_LOWER_BOUND: u64 = 48;
    pub const WINDOW_UPPER_BOUND: u64 = 672;
    // Bounds for `max_tail_walk`, the cap on the backward scan for a populated history slot
    // at `now - window`: bounds worst-case gas after keeper outages; when the scan exhausts
    // the cap the memory falls back to the bookmark (last stored price) instead of reverting.
    pub const MAX_TAIL_WALK_LOWER_BOUND: u64 = 1;
    pub const MAX_TAIL_WALK_UPPER_BOUND: u64 = 96;
    // Cap on `n`, the elapsed-interval multiplier of the rate-of-change caps (48 intervals
    // = 24h). After a gap longer than this the rate-of-change caps are deliberately vacuous
    // — the corridor is the binding layer — and the cap keeps `cap.val * mult * n` far from
    // u128 overflow.
    pub const MAX_RATE_OF_CHANGE_CAP_INTERVALS: u64 = 48;
    // Cap on consecutive-confirmed-down-clamp doublings of the down step (2^4 = 16x): with the
    // Native down_rate_of_change_cap of 25%, the third confirmed clamp already prices a full
    // collapse, while the cap keeps the multiplier bounded if params are set near
    // RATE_OF_CHANGE_CAP_LOWER_BOUND.
    pub const MAX_DOUBLINGS: u32 = 4;

    //
    // Storage
    //

    #[storage]
    pub struct Storage {
        // One parameter set per class — the class set is closed
        independent_params: GuardParams,
        native_params: GuardParams,
        // Consecutive up-clamps per yang; reset by any non-up outcome
        consecutive_up_clamps: Map<ContractAddress, u32>,
        // Consecutive source-confirmed down-clamps per yang; arms the trapdoor doubling
        consecutive_down_clamps: Map<ContractAddress, u32>,
    }

    //
    // Events
    //

    #[event]
    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub enum Event {
        ClampApplied: ClampApplied,
        GuardParamsUpdated: GuardParamsUpdated,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct ClampApplied {
        #[key]
        pub yang: ContractAddress,
        pub raw: Wad,
        pub bounded: Wad,
        pub direction: ClampDirection,
        pub memory: Wad,
        pub trigger: ClampTrigger,
        pub consecutive_clamps: u32,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct GuardParamsUpdated {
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

        fn get_consecutive_clamps(self: @ComponentState<TContractState>, yang: ContractAddress) -> (u32, u32) {
            (self.consecutive_up_clamps.read(yang), self.consecutive_down_clamps.read(yang))
        }

        fn set_params(ref self: ComponentState<TContractState>, class: YangOracleClass, params: GuardParams) {
            assert(
                RATE_OF_CHANGE_CAP_LOWER_BOUND <= params.up_rate_of_change_cap.into()
                    && params.up_rate_of_change_cap.into() <= RATE_OF_CHANGE_CAP_UPPER_BOUND,
                'PG: Param out of bounds',
            );
            assert(
                RATE_OF_CHANGE_CAP_LOWER_BOUND <= params.down_rate_of_change_cap.into()
                    && params.down_rate_of_change_cap.into() <= RATE_OF_CHANGE_CAP_UPPER_BOUND,
                'PG: Param out of bounds',
            );
            assert(
                CORRIDOR_CEILING_LOWER_BOUND <= params.corridor_ceiling.into()
                    && params.corridor_ceiling.into() <= CORRIDOR_CEILING_UPPER_BOUND,
                'PG: Param out of bounds',
            );
            assert(
                CORRIDOR_FLOOR_LOWER_BOUND <= params.corridor_floor.into()
                    && params.corridor_floor.into() <= CORRIDOR_FLOOR_UPPER_BOUND,
                'PG: Param out of bounds',
            );
            assert(
                WINDOW_LOWER_BOUND <= params.window && params.window <= WINDOW_UPPER_BOUND, 'PG: Param out of bounds',
            );
            assert(
                MAX_TAIL_WALK_LOWER_BOUND <= params.max_tail_walk && params.max_tail_walk <= MAX_TAIL_WALK_UPPER_BOUND,
                'PG: Param out of bounds',
            );

            match class {
                YangOracleClass::None => core::panic_with_felt252('PG: Invalid class'),
                YangOracleClass::Independent => self.independent_params.write(params),
                YangOracleClass::Native => self.native_params.write(params),
            }

            self.emit(GuardParamsUpdated { class, params });
        }

        fn reset_consecutive_clamps(ref self: ComponentState<TContractState>, yang: ContractAddress) {
            self.consecutive_up_clamps.write(yang, 0);
            self.consecutive_down_clamps.write(yang, 0);
        }

        // Bounds `candidate` for `yang` under `directive`, using the parameter set of `class`
        // (the host passes the class it already resolved for adapter dispatch) and the price
        // history of `shrine`. Returns the price to store.
        fn bound(
            ref self: ComponentState<TContractState>,
            yang: ContractAddress,
            candidate: Wad,
            directive: Directive,
            class: YangOracleClass,
            shrine: IShrineDispatcher,
        ) -> Wad {
            let params: GuardParams = self.get_params(class);

            let (last_price, cum_now, interval_last) = shrine.get_current_yang_price(yang);
            let interval_now: u64 = get_block_timestamp() / TIME_INTERVAL;
            // Interval idempotence: once a guarded price is stored for an interval, further
            // guarded updates in the same interval hold it (no event or counter writes), so
            // repeated calls can neither stack the per-interval rate-of-change caps nor arm the
            // trapdoor. Same-interval repricing of genuine state changes (e.g. the gate
            // rebase after a redistribution) rides the Exempt path, which bypasses `bound`.
            if interval_last == interval_now {
                return last_price;
            }
            let n: u64 = min(interval_now - interval_last, MAX_RATE_OF_CHANGE_CAP_INTERVALS);

            // Memory: trailing-W average of Shrine's cumulative price, with a linear tail walk
            // for a populated history slot at `now - window`, falling back to the bookmark
            // (the last stored price) when the walk exhausts its cap or history is too young.
            let mut memory: Wad = last_price;
            if interval_now >= params.window {
                let target: u64 = interval_now - params.window;
                if interval_last > target {
                    let stop: u64 = target - min(params.max_tail_walk, target);
                    let mut i: u64 = target;
                    loop {
                        let (tail_price, cum_tail) = shrine.get_yang_price(yang, i);
                        if tail_price.is_non_zero() {
                            let span: u128 = (interval_last - i).into();
                            memory = ((cum_now - cum_tail).into() / span).into();
                            break;
                        }
                        if i == stop {
                            break;
                        }
                        i -= 1;
                    }
                }
            }

            // Upper bound
            let n_u128: u128 = n.into();
            let up_rate_of_change: u128 = params.up_rate_of_change_cap.into();
            let up_rate_of_change_n: Ray = (up_rate_of_change * n_u128).into(); // u128 mul; <= 2e27 * 48, fits u128
            let upper_rate_of_change: Wad = last_price + wadray::rmul_rw(up_rate_of_change_n, last_price);
            let upper_corridor: Wad = memory + wadray::rmul_rw(params.corridor_ceiling, memory);
            let mut upper: Wad = min(upper_rate_of_change, upper_corridor);
            if directive == Directive::BoundDegraded {
                // Degraded venues cannot push the price up at all
                upper = last_price;
            }

            // Lower bound — two speeds: walking pace by default; under consecutive
            // source-confirmed down-clamps, the effective down step doubles (trapdoor)
            let k: u32 = if directive == Directive::BoundConfirmed {
                min(self.consecutive_down_clamps.read(yang), MAX_DOUBLINGS)
            } else {
                0
            };
            let mult: u128 = 2_u128.pow(k);
            let down_rate_of_change: u128 = params.down_rate_of_change_cap.into();
            let corridor_floor_val: u128 = params.corridor_floor.into();
            let down_rate_of_change_eff: Ray = min(down_rate_of_change * mult * n_u128, RAY_ONE).into();
            let corridor_floor_eff: Ray = if directive == Directive::BoundConfirmed {
                min(corridor_floor_val * mult, RAY_ONE).into()
            } else {
                params.corridor_floor
            };
            let lower_rate_of_change: Wad = last_price
                - min(wadray::rmul_rw(down_rate_of_change_eff, last_price), last_price);
            let lower_corridor: Wad = memory - min(wadray::rmul_rw(corridor_floor_eff, memory), memory);
            let lower: Wad = max(lower_rate_of_change, lower_corridor);

            // Clamp + consecutive-clamp counters
            if candidate > upper {
                let final_price: Wad = upper;
                let consecutive_up_clamps: u32 = self.consecutive_up_clamps.read(yang) + 1;
                self.consecutive_up_clamps.write(yang, consecutive_up_clamps);
                self.consecutive_down_clamps.write(yang, 0);
                let trigger: ClampTrigger = if directive == Directive::BoundDegraded {
                    ClampTrigger::DegradedFreeze
                } else if upper == upper_corridor {
                    ClampTrigger::Corridor
                } else {
                    ClampTrigger::RateOfChangeCap
                };
                self
                    .emit(
                        ClampApplied {
                            yang,
                            raw: candidate,
                            bounded: final_price,
                            direction: ClampDirection::Up,
                            memory,
                            trigger,
                            consecutive_clamps: consecutive_up_clamps,
                        },
                    );
                final_price
            } else if candidate < lower {
                let final_price: Wad = lower;
                // The doubling exponent reads the pre-increment count: the first confirmed clamp
                // uses the base step, the second uses x2. Any non-confirmed down-clamp zeroes
                // the counter (a dissenting update resets the exponent).
                let consecutive_down_clamps: u32 = if directive == Directive::BoundConfirmed {
                    self.consecutive_down_clamps.read(yang) + 1
                } else {
                    0
                };
                self.consecutive_down_clamps.write(yang, consecutive_down_clamps);
                self.consecutive_up_clamps.write(yang, 0);
                let trigger: ClampTrigger = if lower == lower_corridor {
                    ClampTrigger::Corridor
                } else {
                    ClampTrigger::RateOfChangeCap
                };
                self
                    .emit(
                        ClampApplied {
                            yang,
                            raw: candidate,
                            bounded: final_price,
                            direction: ClampDirection::Down,
                            memory,
                            trigger,
                            consecutive_clamps: consecutive_down_clamps,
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
