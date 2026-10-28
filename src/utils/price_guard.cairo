// Price guard: bounds every non-exempt oracle candidate price by
// (1) per-interval rate caps anchored to the last stored Shrine price, and
// (2) a corridor anchored to a trailing-average "memory" of the stored price history,
// with a two-speed downside: a walking pace under dissent, and a doubling trapdoor
// under source-confirmed collapses.
//
// The guard is a component embedded by its host (Seer v2); the host gates access
// and passes in the Shrine used for price history.
#[starknet::component]
pub mod price_guard_component {
    use core::cmp::{max, min};
    use core::num::traits::{Pow, Zero};
    use opus::core::shrine::shrine::TIME_INTERVAL;
    use opus::interfaces::IShrine::{IShrineDispatcher, IShrineDispatcherTrait};
    use opus::types::{ClampDirection, Directive, GuardParams, YangClass};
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

    // Lower bound for `up_cap`/`down_cap`, the per-interval rate caps applied to the last
    // stored price. Below 5% per 30-min interval, a cap would clamp routine honest volatility
    // of the loosest listed assets and turn the guard into a tracking bottleneck.
    pub const RATE_CAP_LOWER: u128 = 5 * RAY_PERCENT;
    // Upper bound for the rate caps: 100% per interval means "at most a doubling (up) or a
    // full drawdown (down) per 30 minutes" — beyond that a rate cap no longer bounds anything.
    pub const RATE_CAP_UPPER: u128 = 100 * RAY_PERCENT;
    // Lower bound for `corridor_up`, the corridor ceiling width above the trailing-average memory.
    // Tighter than +25% would pin honest dissent-path rallies of volatile assets to the ceiling.
    pub const CORRIDOR_UP_LOWER: u128 = 25 * RAY_PERCENT;
    // Upper bound for `corridor_up`: at +200% (3x the trailing average) a 10x error is still cut to
    // less than a third of its claim; anything wider stops being order-of-magnitude protection.
    pub const CORRIDOR_UP_UPPER: u128 = 200 * RAY_PERCENT;
    // Lower bound for `corridor_down`, the static corridor floor below the memory. A floor tighter
    // than -50% would fight genuine crashes whenever a witness dissents.
    pub const CORRIDOR_DOWN_LOWER: u128 = 50 * RAY_PERCENT;
    // Upper bound for `corridor_down`, capped at 95% so the dissent-path floor never fully opens;
    // only the confirmed fast lane (trapdoor doubling, capped at 100%) may price to zero.
    pub const CORRIDOR_DOWN_UPPER: u128 = 95 * RAY_PERCENT;
    // Bounds for `window`, the trailing-average span in 30-min Shrine intervals:
    // 48 = 1 day (short enough that catch-up drift tracks genuine repricings in days),
    // 672 = 14 days (long enough memory without freezing genuine regime moves for weeks).
    pub const WINDOW_LOWER: u64 = 48;
    pub const WINDOW_UPPER: u64 = 672;
    // Bounds for `max_tail_walk`, the cap on the backward scan for a populated history slot
    // at `now - window`: bounds worst-case gas after keeper outages; when the scan exhausts
    // the cap the memory falls back to the bookmark (last stored price) instead of reverting.
    pub const MAX_TAIL_WALK_LOWER: u64 = 1;
    pub const MAX_TAIL_WALK_UPPER: u64 = 96;
    // Cap on `n`, the elapsed-interval multiplier of the rate caps (48 intervals = 24h).
    // After a gap longer than this the rate caps are deliberately vacuous — the corridor is
    // the binding layer — and the cap keeps `cap.val * mult * n` far from u128 overflow.
    pub const MAX_RATE_CAP_INTERVALS: u64 = 48;
    // Cap on consecutive-confirmed-pin doublings of the down step (2^4 = 16x): with the
    // Native down_cap of 25%, the third confirmed pin already prices a full collapse, while
    // the cap keeps the multiplier bounded if params are set near RATE_CAP_LOWER.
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
        up_pins: Map<ContractAddress, u32>,
        // Consecutive source-confirmed down-clamps per yang; arms the trapdoor doubling
        down_pins: Map<ContractAddress, u32>,
    }

    //
    // Events
    //

    #[event]
    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub enum Event {
        ClampApplied: ClampApplied,
        CorridorPinned: CorridorPinned,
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
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct CorridorPinned {
        #[key]
        pub yang: ContractAddress,
        pub count: u32,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct GuardParamsUpdated {
        pub class: YangClass,
        pub params: GuardParams,
    }

    //
    // Internal functions
    //

    #[generate_trait]
    pub impl PriceGuardHelpers<
        TContractState, +HasComponent<TContractState>,
    > of PriceGuardHelpersTrait<TContractState> {
        fn get_params(self: @ComponentState<TContractState>, class: YangClass) -> GuardParams {
            match class {
                YangClass::None => core::panic_with_felt252('PG: Invalid class'),
                YangClass::Independent => self.independent_params.read(),
                YangClass::Native => self.native_params.read(),
            }
        }

        fn get_pins(self: @ComponentState<TContractState>, yang: ContractAddress) -> (u32, u32) {
            (self.up_pins.read(yang), self.down_pins.read(yang))
        }

        fn set_params(ref self: ComponentState<TContractState>, class: YangClass, params: GuardParams) {
            assert(
                RATE_CAP_LOWER <= params.up_cap.into() && params.up_cap.into() <= RATE_CAP_UPPER,
                'PG: Param out of bounds',
            );
            assert(
                RATE_CAP_LOWER <= params.down_cap.into() && params.down_cap.into() <= RATE_CAP_UPPER,
                'PG: Param out of bounds',
            );
            assert(
                CORRIDOR_UP_LOWER <= params.corridor_up.into() && params.corridor_up.into() <= CORRIDOR_UP_UPPER,
                'PG: Param out of bounds',
            );
            assert(
                CORRIDOR_DOWN_LOWER <= params.corridor_down.into()
                    && params.corridor_down.into() <= CORRIDOR_DOWN_UPPER,
                'PG: Param out of bounds',
            );
            assert(WINDOW_LOWER <= params.window && params.window <= WINDOW_UPPER, 'PG: Param out of bounds');
            assert(
                MAX_TAIL_WALK_LOWER <= params.max_tail_walk && params.max_tail_walk <= MAX_TAIL_WALK_UPPER,
                'PG: Param out of bounds',
            );

            match class {
                YangClass::None => core::panic_with_felt252('PG: Invalid class'),
                YangClass::Independent => self.independent_params.write(params),
                YangClass::Native => self.native_params.write(params),
            }

            self.emit(GuardParamsUpdated { class, params });
        }

        // Called by the host on the `Exempt` path; writes only on change (storage-write hygiene)
        fn reset_pins(ref self: ComponentState<TContractState>, yang: ContractAddress) {
            if self.up_pins.read(yang).is_non_zero() {
                self.up_pins.write(yang, 0);
            }
            if self.down_pins.read(yang).is_non_zero() {
                self.down_pins.write(yang, 0);
            }
        }

        // Bounds `candidate` for `yang` under `directive`, using the parameter set of `class`
        // (the host passes the class it already resolved for adapter dispatch) and the price
        // history of `shrine`. Returns the price to store.
        fn bound(
            ref self: ComponentState<TContractState>,
            yang: ContractAddress,
            candidate: Wad,
            directive: Directive,
            class: YangClass,
            shrine: IShrineDispatcher,
        ) -> Wad {
            let params: GuardParams = self.get_params(class);

            let (last_price, cum_now, interval_last) = shrine.get_current_yang_price(yang);
            let interval_now: u64 = get_block_timestamp() / TIME_INTERVAL;
            // Interval idempotence: once a guarded price is stored for an interval, further
            // guarded updates in the same interval hold it (no event or pin writes), so
            // repeated calls can neither stack the per-interval rate caps nor arm the
            // trapdoor. Same-interval repricing of genuine state changes (e.g. the gate
            // rebase after a redistribution) rides the Exempt path, which bypasses `bound`.
            if interval_last == interval_now {
                return last_price;
            }
            let n: u64 = min(interval_now - interval_last, MAX_RATE_CAP_INTERVALS);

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
            let up_cap_val: u128 = params.up_cap.into();
            let up_cap_n: Ray = (up_cap_val * n_u128).into(); // u128 mul; <= 2e27 * 48, fits u128
            let upper_rate: Wad = last_price + wadray::rmul_rw(up_cap_n, last_price);
            let upper_corridor: Wad = memory + wadray::rmul_rw(params.corridor_up, memory);
            let mut upper: Wad = min(upper_rate, upper_corridor);
            if directive == Directive::BoundDegraded {
                // Degraded venues cannot push the price up at all
                upper = last_price;
            }

            // Lower bound — two speeds: walking pace by default; under consecutive
            // source-confirmed down-pins, the effective down step doubles (trapdoor)
            let k: u32 = if directive == Directive::BoundConfirmed {
                min(self.down_pins.read(yang), MAX_DOUBLINGS)
            } else {
                0
            };
            let mult: u128 = 2_u128.pow(k);
            let down_cap_val: u128 = params.down_cap.into();
            let corridor_down_val: u128 = params.corridor_down.into();
            let down_cap_eff: Ray = min(down_cap_val * mult * n_u128, RAY_ONE).into();
            let corridor_down_eff: Ray = if directive == Directive::BoundConfirmed {
                min(corridor_down_val * mult, RAY_ONE).into()
            } else {
                params.corridor_down
            };
            let lower_rate: Wad = last_price - min(wadray::rmul_rw(down_cap_eff, last_price), last_price);
            let lower_corridor: Wad = memory - min(wadray::rmul_rw(corridor_down_eff, memory), memory);
            let lower: Wad = max(lower_rate, lower_corridor);

            // Clamp + pins (pins written only on change)
            if candidate > upper {
                let final_price: Wad = upper;
                let up_pins: u32 = self.up_pins.read(yang) + 1;
                self.up_pins.write(yang, up_pins);
                if self.down_pins.read(yang).is_non_zero() {
                    self.down_pins.write(yang, 0);
                }
                self
                    .emit(
                        ClampApplied {
                            yang, raw: candidate, bounded: final_price, direction: ClampDirection::Up, memory,
                        },
                    );
                if upper == upper_corridor || directive == Directive::BoundDegraded {
                    self.emit(CorridorPinned { yang, count: up_pins });
                }
                final_price
            } else if candidate < lower {
                let final_price: Wad = lower;
                // The doubling exponent reads the pre-increment count: the first confirmed pin
                // uses the base step, the second uses x2. Any non-confirmed down-clamp zeroes
                // the streak (a dissenting update resets the exponent).
                let down_pins: u32 = if directive == Directive::BoundConfirmed {
                    self.down_pins.read(yang) + 1
                } else {
                    0
                };
                if self.down_pins.read(yang) != down_pins {
                    self.down_pins.write(yang, down_pins);
                }
                if self.up_pins.read(yang).is_non_zero() {
                    self.up_pins.write(yang, 0);
                }
                self
                    .emit(
                        ClampApplied {
                            yang, raw: candidate, bounded: final_price, direction: ClampDirection::Down, memory,
                        },
                    );
                if lower == lower_corridor {
                    self.emit(CorridorPinned { yang, count: down_pins });
                }
                final_price
            } else {
                self.reset_pins(yang);
                candidate
            }
        }
    }
}
