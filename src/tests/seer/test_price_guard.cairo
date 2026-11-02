mod test_price_guard {
    use core::num::traits::Zero;
    use opus::interfaces::IShrine::{IShrineDispatcher, IShrineDispatcherTrait};
    use opus::tests::common;
    use opus::tests::seer::utils::seer_utils;
    use opus::tests::shrine::utils::shrine_utils;
    use opus::tests::utils::mock_price_guard::{
        IMockPriceGuardDispatcher, IMockPriceGuardDispatcherTrait, mock_price_guard,
    };
    use opus::types::{BoundDirective, ClampDirection, ClampTrigger, GuardParams, YangOracleClass};
    use opus::utils::price_guard::price_guard_component;
    use snforge_std::{
        CheatSpan, ContractClassTrait, DeclareResultTrait, EventSpyAssertionsTrait, cheat_caller_address, declare,
        spy_events, start_cheat_caller_address, stop_cheat_caller_address,
    };
    use starknet::ContractAddress;
    use wadray::{RAY_PERCENT, WAD_ONE, Wad};

    const START_PRICE: u128 = 100 * WAD_ONE; // 100 (wad)

    //
    // Setup helpers
    //

    fn setup() -> (IShrineDispatcher, IMockPriceGuardDispatcher, ContractAddress) {
        let shrine: IShrineDispatcher = shrine_utils::shrine_deploy_and_setup(Option::None);
        let yang: ContractAddress = common::YANG1_ADDR;

        cheat_caller_address(shrine.contract_address, common::SHRINE_ADMIN, CheatSpan::TargetCalls(1));
        shrine
            .add_yang(
                yang, common::YANG1_THRESHOLD.into(), START_PRICE.into(), common::YANG1_BASE_RATE.into(), Zero::zero(),
            );

        let mut calldata: Array<felt252> = array![shrine.contract_address.into()];
        seer_utils::std_independent_guard().serialize(ref calldata);
        seer_utils::std_native_guard().serialize(ref calldata);
        let guard_class = *declare("mock_price_guard").unwrap().contract_class();
        let (guard_addr, _) = guard_class.deploy(@calldata).expect('guard deploy failed');

        (shrine, IMockPriceGuardDispatcher { contract_address: guard_addr }, yang)
    }

    // Advances one interval at a time, storing `price` for `yang` each interval
    fn seed_flat(shrine: IShrineDispatcher, yang: ContractAddress, price: Wad, intervals: u64) {
        start_cheat_caller_address(shrine.contract_address, common::SHRINE_ADMIN);
        let mut i: u64 = 0;
        while i != intervals {
            common::advance_intervals(1);
            shrine.advance(yang, price);
            i += 1;
        }
        stop_cheat_caller_address(shrine.contract_address);
    }

    // Stores the guard's output in Shrine for the current interval, as the Seer would
    fn store(shrine: IShrineDispatcher, yang: ContractAddress, price: Wad) {
        cheat_caller_address(shrine.contract_address, common::SHRINE_ADMIN, CheatSpan::TargetCalls(1));
        shrine.advance(yang, price);
    }

    fn clamp_applied_event(
        guard: IMockPriceGuardDispatcher,
        yang: ContractAddress,
        raw: Wad,
        bounded: Wad,
        direction: ClampDirection,
        memory: Wad,
        trigger: ClampTrigger,
        consecutive_clamps: u32,
    ) -> (ContractAddress, mock_price_guard::Event) {
        (
            guard.contract_address,
            mock_price_guard::Event::PriceGuardEvent(
                price_guard_component::Event::ClampApplied(
                    price_guard_component::ClampApplied {
                        yang, raw, bounded, direction, memory, trigger, consecutive_clamps,
                    },
                ),
            ),
        )
    }

    //
    // Case 1: upward clamp — rate-of-change cap binds first, then the corridor ceiling
    //

    #[test]
    fn test_up_clamp_rate_of_change_cap_then_corridor() {
        let (shrine, guard, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), 100);
        common::advance_intervals(1);

        let mut spy = spy_events();
        let candidate: Wad = (300 * WAD_ONE).into();
        let bounded: Wad = guard.bound(yang, candidate, BoundDirective::DownAccelerated, YangOracleClass::Native);

        // rate-of-change cap x1.5 binds under the corridor ceiling (2 x 100e18)
        let expected_first: Wad = (150 * WAD_ONE).into();
        assert(bounded == expected_first, 'wrong first clamp');
        assert(guard.get_consecutive_clamps(yang) == (1, 0), 'wrong clamp counts #1');
        spy
            .assert_emitted(
                @array![
                    clamp_applied_event(
                        guard,
                        yang,
                        candidate,
                        expected_first,
                        ClampDirection::Up,
                        START_PRICE.into(),
                        ClampTrigger::RateOfChangeCap,
                        1,
                    ),
                ],
            );

        // next interval: rate-of-change cap allows x1.5 again (225e18), but the corridor ceiling
        // anchored to the trailing average now binds
        store(shrine, yang, bounded);
        common::advance_intervals(1);

        let bounded: Wad = guard.bound(yang, candidate, BoundDirective::DownAccelerated, YangOracleClass::Native);
        // memory = (94 x 100e18 + 150e18) / 95 = 100526315789473684210 (floor);
        // corridor ceiling = 2 x memory
        let expected_memory: Wad = 100526315789473684210_u128.into();
        let expected_second: Wad = 201052631578947368420_u128.into();
        assert(bounded == expected_second, 'wrong second clamp');
        assert(guard.get_consecutive_clamps(yang) == (2, 0), 'wrong clamp counts #2');
        spy
            .assert_emitted(
                @array![
                    clamp_applied_event(
                        guard,
                        yang,
                        candidate,
                        expected_second,
                        ClampDirection::Up,
                        expected_memory,
                        ClampTrigger::CorridorEdge,
                        2,
                    ),
                ],
            );
    }

    //
    // Case 2: walking pace under dissent
    //

    #[test]
    fn test_walking_pace_dissent() {
        let (shrine, guard, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), 100);
        common::advance_intervals(1);

        let bounded: Wad = guard.bound(yang, (10 * WAD_ONE).into(), BoundDirective::Standard, YangOracleClass::Native);

        // down_rate_of_change_cap 25% binds (75e18); the corridor floor (20e18) does not
        assert(bounded == (75 * WAD_ONE).into(), 'wrong dissent walk');
        // `Standard` never escalates the acceleration
        assert(guard.get_consecutive_clamps(yang) == (0, 0), 'wrong clamp counts');
    }

    //
    // Case 3: the DownAccelerated fast lane doubles the down step per consecutive clamp
    //

    #[test]
    fn test_down_accelerated_collapse() {
        let (shrine, guard, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), 100);
        let candidate: Wad = WAD_ONE.into();

        // k = 0: base step 25%
        common::advance_intervals(1);
        let bounded: Wad = guard.bound(yang, candidate, BoundDirective::DownAccelerated, YangOracleClass::Native);
        assert(bounded == (75 * WAD_ONE).into(), 'wrong accelerated step 1');
        assert(guard.get_consecutive_clamps(yang) == (0, 1), 'wrong clamp counts #1');
        store(shrine, yang, bounded);

        // k = 1: step doubles to 50%; the floor fully opens (80% x 2 capped at 100%)
        common::advance_intervals(1);
        let bounded: Wad = guard.bound(yang, candidate, BoundDirective::DownAccelerated, YangOracleClass::Native);
        assert(bounded == 37500000000000000000_u128.into(), 'wrong accelerated step 2');
        assert(guard.get_consecutive_clamps(yang) == (0, 2), 'wrong clamp counts #2');
        store(shrine, yang, bounded);

        // k = 2: step 100% -> lower bound 0; the candidate is accepted and counters reset —
        // an accelerated -99% collapse fully priced in 3 updates (~90 min)
        common::advance_intervals(1);
        let bounded: Wad = guard.bound(yang, candidate, BoundDirective::DownAccelerated, YangOracleClass::Native);
        assert(bounded == candidate, 'wrong accelerated step 3');
        assert(guard.get_consecutive_clamps(yang) == (0, 0), 'wrong clamp counts #3');
    }

    //
    // Case 4: a `Standard` update resets the acceleration streak
    //

    #[test]
    fn test_standard_resets_acceleration() {
        let (shrine, guard, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), 100);
        let candidate: Wad = (10 * WAD_ONE).into();

        common::advance_intervals(1);
        let bounded: Wad = guard.bound(yang, candidate, BoundDirective::DownAccelerated, YangOracleClass::Native);
        assert(bounded == (75 * WAD_ONE).into(), 'wrong step 1');
        assert(guard.get_consecutive_clamps(yang) == (0, 1), 'wrong clamp counts #1');
        store(shrine, yang, bounded);

        // dissent down-clamp: base 25% step off 75e18, and the streak zeroes
        common::advance_intervals(1);
        let bounded: Wad = guard.bound(yang, candidate, BoundDirective::Standard, YangOracleClass::Native);
        assert(bounded == 56250000000000000000_u128.into(), 'wrong step 2');
        assert(guard.get_consecutive_clamps(yang) == (0, 0), 'wrong clamp counts #2');
        store(shrine, yang, bounded);

        // confirmed again: k restarts at 0 (base step)
        common::advance_intervals(1);
        let bounded: Wad = guard.bound(yang, candidate, BoundDirective::DownAccelerated, YangOracleClass::Native);
        assert(bounded == 42187500000000000000_u128.into(), 'wrong step 3');
        assert(guard.get_consecutive_clamps(yang) == (0, 1), 'wrong clamp counts #3');
    }

    //
    // Case 5: degraded — upward moves frozen, downward drift allowed at walking pace
    //

    #[test]
    fn test_degraded_freezes_up() {
        let (shrine, guard, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), 100);

        common::advance_intervals(1);
        let mut spy = spy_events();
        let candidate: Wad = (300 * WAD_ONE).into();
        let bounded: Wad = guard.bound(yang, candidate, BoundDirective::UpFrozen, YangOracleClass::Native);
        // stores the last price exactly
        assert(bounded == START_PRICE.into(), 'wrong degraded freeze');
        spy
            .assert_emitted(
                @array![
                    clamp_applied_event(
                        guard,
                        yang,
                        candidate,
                        START_PRICE.into(),
                        ClampDirection::Up,
                        START_PRICE.into(),
                        ClampTrigger::UpFreeze,
                        1,
                    ),
                ],
            );
        // downward drift is allowed, at walking pace (no store in between: the same
        // 100e18 baseline serves all three directive outcomes)
        let bounded: Wad = guard.bound(yang, (70 * WAD_ONE).into(), BoundDirective::UpFrozen, YangOracleClass::Native);
        assert(bounded == (75 * WAD_ONE).into(), 'wrong degraded walk');

        let bounded: Wad = guard.bound(yang, (80 * WAD_ONE).into(), BoundDirective::UpFrozen, YangOracleClass::Native);
        assert(bounded == (80 * WAD_ONE).into(), 'wrong degraded accept');
    }

    //
    // Case 6: bookmark fallback — young history and exhausted tail walks never panic
    //

    #[test]
    fn test_bookmark_fallback() {
        let (_shrine, guard, yang) = setup();
        // only the seed price from add_yang exists

        // add_yang seeds the start price at the previous interval, so the guard already
        // runs one interval after the only stored price (n = 1)
        let mut spy = spy_events();
        let candidate: Wad = (300 * WAD_ONE).into();
        let bounded: Wad = guard.bound(yang, candidate, BoundDirective::Standard, YangOracleClass::Native);
        // memory falls back to the bookmark (the last stored price)
        let expected: Wad = (150 * WAD_ONE).into();
        assert(bounded == expected, 'wrong bookmark clamp');
        spy
            .assert_emitted(
                @array![
                    clamp_applied_event(
                        guard,
                        yang,
                        candidate,
                        expected,
                        ClampDirection::Up,
                        START_PRICE.into(),
                        ClampTrigger::RateOfChangeCap,
                        1,
                    ),
                ],
            );

        // after minimum memory + tail walk's worth of empty intervals, the guard still
        // prices off the bookmark: rate-of-change caps go vacuous (n capped), corridor binds
        common::advance_intervals(96 + 48 + 1);
        let bounded: Wad = guard.bound(yang, candidate, BoundDirective::Standard, YangOracleClass::Native);
        assert(bounded == (200 * WAD_ONE).into(), 'wrong stale-history clamp');
    }

    //
    // Case 7: tail walk across a gap — memory averages over the lengthened span
    //

    #[test]
    fn test_tail_walk_across_gap() {
        let (shrine, guard, yang) = setup();
        // 5 intervals at 200e18, a 10-interval gap, then 90 intervals at 100e18;
        // the memory anchor target (now - 96) lands inside the gap and the walk finds the
        // 200e18-era slot, averaging (10 x 200e18 + 90 x 100e18) / 100 = 110e18
        seed_flat(shrine, yang, (200 * WAD_ONE).into(), 5);
        common::advance_intervals(10);
        seed_flat(shrine, yang, START_PRICE.into(), 90);
        common::advance_intervals(1);

        let mut spy = spy_events();
        let candidate: Wad = (300 * WAD_ONE).into();
        let bounded: Wad = guard.bound(yang, candidate, BoundDirective::Standard, YangOracleClass::Native);

        let expected_memory: Wad = (110 * WAD_ONE).into();
        let expected: Wad = (150 * WAD_ONE).into(); // rate-of-change cap binds under corridor 220e18
        assert(bounded == expected, 'wrong gap clamp');
        spy
            .assert_emitted(
                @array![
                    clamp_applied_event(
                        guard,
                        yang,
                        candidate,
                        expected,
                        ClampDirection::Up,
                        expected_memory,
                        ClampTrigger::RateOfChangeCap,
                        1,
                    ),
                ],
            );
    }

    //
    // Case 8: elapsed-interval multiplier is capped — the corridor is the binding layer
    //

    #[test]
    fn test_rate_of_change_cap_interval_cap() {
        let (shrine, guard, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), 100);
        // 60 intervals without updates: n caps at 48
        common::advance_intervals(60);

        let mut spy = spy_events();
        // up: rate-of-change cap allows x25 (2500e18); corridor ceiling 200e18 binds
        let bounded: Wad = guard
            .bound(yang, (5000 * WAD_ONE).into(), BoundDirective::DownAccelerated, YangOracleClass::Native);
        assert(bounded == (200 * WAD_ONE).into(), 'wrong capped up');
        spy
            .assert_emitted(
                @array![
                    clamp_applied_event(
                        guard,
                        yang,
                        (5000 * WAD_ONE).into(),
                        (200 * WAD_ONE).into(),
                        ClampDirection::Up,
                        START_PRICE.into(),
                        ClampTrigger::CorridorEdge,
                        1,
                    ),
                ],
            );

        // down: rate-of-change cap fully opens (25% x 48 capped at 100%); corridor floor 20e18 binds
        let bounded: Wad = guard.bound(yang, WAD_ONE.into(), BoundDirective::Standard, YangOracleClass::Native);
        assert(bounded == (20 * WAD_ONE).into(), 'wrong capped down');
        // dissent floor clamp: consecutive_clamps stays zeroed (counts confirmed clamps only)
        spy
            .assert_emitted(
                @array![
                    clamp_applied_event(
                        guard,
                        yang,
                        WAD_ONE.into(),
                        (20 * WAD_ONE).into(),
                        ClampDirection::Down,
                        START_PRICE.into(),
                        ClampTrigger::CorridorEdge,
                        0,
                    ),
                ],
            );
    }

    //
    // Interval idempotence: a guarded call in an already-priced interval holds the price
    //

    #[test]
    fn test_same_interval_guarded_repeat_holds() {
        let (shrine, guard, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), 100);
        // the last seed stored a price for the CURRENT interval: any guarded candidate
        // now returns it unchanged, counting no clamps in either direction
        let bounded: Wad = guard
            .bound(yang, (300 * WAD_ONE).into(), BoundDirective::DownAccelerated, YangOracleClass::Native);
        assert(bounded == START_PRICE.into(), 'repeat should hold up');
        let bounded: Wad = guard.bound(yang, WAD_ONE.into(), BoundDirective::DownAccelerated, YangOracleClass::Native);
        assert(bounded == START_PRICE.into(), 'repeat should hold down');
        assert(guard.get_consecutive_clamps(yang) == (0, 0), 'repeat should not clamp');
    }

    //
    // Case 9: parameter validation
    //

    fn set_bad_params(params: GuardParams) {
        let (_, guard, _) = setup();
        guard.set_params(YangOracleClass::Native, params);
    }

    #[test]
    #[should_panic(expected: 'PG: Param out of bounds')]
    fn test_up_rate_of_change_cap_too_low() {
        let mut params = seer_utils::std_native_guard();
        params.up_rate_of_change_cap = (4 * RAY_PERCENT).into();
        set_bad_params(params);
    }

    #[test]
    #[should_panic(expected: 'PG: Param out of bounds')]
    fn test_up_rate_of_change_cap_too_high() {
        let mut params = seer_utils::std_native_guard();
        params.up_rate_of_change_cap = (101 * RAY_PERCENT).into();
        set_bad_params(params);
    }

    #[test]
    #[should_panic(expected: 'PG: Param out of bounds')]
    fn test_down_rate_of_change_cap_too_low() {
        let mut params = seer_utils::std_native_guard();
        params.down_rate_of_change_cap = (4 * RAY_PERCENT).into();
        set_bad_params(params);
    }

    #[test]
    #[should_panic(expected: 'PG: Param out of bounds')]
    fn test_down_rate_of_change_cap_too_high() {
        let mut params = seer_utils::std_native_guard();
        params.down_rate_of_change_cap = (101 * RAY_PERCENT).into();
        set_bad_params(params);
    }

    #[test]
    #[should_panic(expected: 'PG: Param out of bounds')]
    fn test_corridor_ceiling_too_low() {
        let mut params = seer_utils::std_native_guard();
        params.corridor_ceiling = (24 * RAY_PERCENT).into();
        set_bad_params(params);
    }

    #[test]
    #[should_panic(expected: 'PG: Param out of bounds')]
    fn test_corridor_ceiling_too_high() {
        let mut params = seer_utils::std_native_guard();
        params.corridor_ceiling = (201 * RAY_PERCENT).into();
        set_bad_params(params);
    }

    #[test]
    #[should_panic(expected: 'PG: Param out of bounds')]
    fn test_corridor_floor_too_low() {
        let mut params = seer_utils::std_native_guard();
        params.corridor_floor = (49 * RAY_PERCENT).into();
        set_bad_params(params);
    }

    #[test]
    #[should_panic(expected: 'PG: Param out of bounds')]
    fn test_corridor_floor_too_high() {
        let mut params = seer_utils::std_native_guard();
        params.corridor_floor = (96 * RAY_PERCENT).into();
        set_bad_params(params);
    }

    #[test]
    #[should_panic(expected: 'PG: Param out of bounds')]
    fn test_minimum_memory_intervals_too_low() {
        let mut params = seer_utils::std_native_guard();
        params.minimum_memory_intervals = 47;
        set_bad_params(params);
    }

    #[test]
    #[should_panic(expected: 'PG: Param out of bounds')]
    fn test_minimum_memory_intervals_too_high() {
        let mut params = seer_utils::std_native_guard();
        params.minimum_memory_intervals = 673;
        set_bad_params(params);
    }

    #[test]
    #[should_panic(expected: 'PG: Param out of bounds')]
    fn test_tail_walk_too_low() {
        let mut params = seer_utils::std_native_guard();
        params.max_tail_walk = 0;
        set_bad_params(params);
    }

    #[test]
    #[should_panic(expected: 'PG: Param out of bounds')]
    fn test_tail_walk_too_high() {
        let mut params = seer_utils::std_native_guard();
        params.max_tail_walk = 97;
        set_bad_params(params);
    }

    #[test]
    #[should_panic(expected: 'PG: Invalid class')]
    fn test_set_params_invalid_class() {
        let (_, guard, _) = setup();
        guard.set_params(YangOracleClass::None, seer_utils::std_native_guard());
    }

    #[test]
    #[should_panic(expected: 'PG: Invalid class')]
    fn test_get_params_invalid_class() {
        let (_, guard, _) = setup();
        guard.get_params(YangOracleClass::None);
    }

    //
    // Case 10: counter hygiene — inside-accepts and reset_consecutive_clamps zero the counters
    //

    #[test]
    fn test_consecutive_clamps_reset() {
        let (shrine, guard, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), 100);

        common::advance_intervals(1);
        guard.bound(yang, (300 * WAD_ONE).into(), BoundDirective::DownAccelerated, YangOracleClass::Native);
        assert(guard.get_consecutive_clamps(yang) == (1, 0), 'wrong clamp counts #1');

        // inside accept resets
        guard.bound(yang, (110 * WAD_ONE).into(), BoundDirective::DownAccelerated, YangOracleClass::Native);
        assert(guard.get_consecutive_clamps(yang) == (0, 0), 'wrong clamp counts #2');

        guard.bound(yang, (300 * WAD_ONE).into(), BoundDirective::DownAccelerated, YangOracleClass::Native);
        assert(guard.get_consecutive_clamps(yang) == (1, 0), 'wrong clamp counts #3');

        // explicit reset (the host's Exempt path)
        guard.reset_consecutive_clamps(yang);
        assert(guard.get_consecutive_clamps(yang) == (0, 0), 'wrong clamp counts #4');
    }

    //
    // Case 11: per-class parameter routing
    //

    #[test]
    fn test_class_separation() {
        let (shrine, guard, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), 100);
        common::advance_intervals(1);

        let candidate: Wad = (300 * WAD_ONE).into();
        let independent_bounded: Wad = guard
            .bound(yang, candidate, BoundDirective::Standard, YangOracleClass::Independent);
        assert(independent_bounded == (125 * WAD_ONE).into(), 'wrong independent clamp');

        let native_bounded: Wad = guard.bound(yang, candidate, BoundDirective::Standard, YangOracleClass::Native);
        assert(native_bounded == (150 * WAD_ONE).into(), 'wrong native clamp');

        let expected_cap: wadray::Ray = (25 * RAY_PERCENT).into();
        assert(
            guard.get_params(YangOracleClass::Independent).up_rate_of_change_cap == expected_cap,
            'wrong independent params',
        );
    }
}
