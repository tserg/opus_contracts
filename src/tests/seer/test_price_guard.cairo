mod test_price_guard {
    use core::cmp::{max, min};
    use core::num::traits::{Bounded, Zero};
    use core::poseidon::poseidon_hash_span;
    use opus::core::shrine::shrine::TIME_INTERVAL;
    use opus::interfaces::IShrine::{IShrineDispatcher, IShrineDispatcherTrait};
    use opus::tests::common;
    use opus::tests::seer::utils::seer_utils;
    use opus::tests::shrine::utils::shrine_utils;
    use opus::tests::utils::mock_price_guard::{
        IMockPriceGuardDispatcher, IMockPriceGuardDispatcherTrait, mock_price_guard,
    };
    use opus::types::{Bound, BoundDirective, ConsecutiveClamps, DownAcceleratedPause, GuardParams, YangAdapterClass};
    use opus::utils::price_guard::{IPriceGuardDispatcher, IPriceGuardDispatcherTrait, price_guard_component};
    use snforge_std::{
        CheatSpan, ContractClassTrait, DeclareResultTrait, EventSpyAssertionsTrait, cheat_caller_address, declare,
        spy_events, start_cheat_caller_address, stop_cheat_caller_address,
    };
    use starknet::{ContractAddress, get_block_timestamp};
    use wadray::{RAY_ONE, RAY_PERCENT, Ray, WAD_ONE, Wad};

    const START_PRICE: u128 = 100 * WAD_ONE; // 100 (wad)

    // Long enough to fill the native window (192 intervals), so a native yang's rises are bounded by
    // its trailing average rather than held for want of one
    const NATIVE_HISTORY: u64 = 200;

    //
    // Setup helpers
    //

    // Deploys the mock host and returns its two surfaces: the guard's embedded `IPriceGuard`
    // (`guard`) and the test-only `bound`/`reset_consecutive_clamps` entrypoints (`host`)
    fn setup() -> (IShrineDispatcher, IPriceGuardDispatcher, IMockPriceGuardDispatcher, ContractAddress) {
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

        (
            shrine,
            IPriceGuardDispatcher { contract_address: guard_addr },
            IMockPriceGuardDispatcher { contract_address: guard_addr },
            yang,
        )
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

    fn candidate_bounded_event(
        guard: IPriceGuardDispatcher,
        yang: ContractAddress,
        candidate: Wad,
        final: Wad,
        trailing_average: Wad,
        bound: Bound,
        consecutive_clamps: ConsecutiveClamps,
    ) -> (ContractAddress, mock_price_guard::Event) {
        (
            guard.contract_address,
            mock_price_guard::Event::PriceGuardEvent(
                price_guard_component::Event::CandidateBounded(
                    price_guard_component::CandidateBounded {
                        yang, candidate, final, trailing_average, bound, consecutive_clamps,
                    },
                ),
            ),
        )
    }

    fn guard_params_updated_event(
        guard: IPriceGuardDispatcher, class: YangAdapterClass, params: GuardParams,
    ) -> (ContractAddress, mock_price_guard::Event) {
        (
            guard.contract_address,
            mock_price_guard::Event::PriceGuardEvent(
                price_guard_component::Event::GuardParamsUpdated(
                    price_guard_component::GuardParamsUpdated { class, params },
                ),
            ),
        )
    }

    //
    // Case 1: upward clamp — the speed band binds first, then the depth band's ceiling
    //

    #[test]
    fn test_up_clamp_speed_band_then_depth_band() {
        let (shrine, guard, host, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), 100);
        common::advance_intervals(1);

        let mut spy = spy_events();
        let candidate: Wad = (150 * WAD_ONE).into();
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::Standard, YangAdapterClass::Independent);

        // the speed band's x1.25 edge binds under the depth band's ceiling (1.36 x 100e18)
        let expected_first: Wad = (125 * WAD_ONE).into();
        assert_eq!(bounded, expected_first, "wrong first clamp");
        assert_eq!(guard.get_consecutive_clamps(yang), ConsecutiveClamps::Up(1), "wrong clamp counts #1");

        // next interval: the rate-of-change cap allows x1.25 again (156.25e18), but the
        // the depth band's ceiling anchored to the trailing average now binds
        store(shrine, yang, bounded);
        common::advance_intervals(1);

        let bounded: Wad = host.bound(yang, candidate, BoundDirective::Standard, YangAdapterClass::Independent);
        // memory = (cum_now - cum_tail) / span = 9525e18 / 95 = 100263157894736842105
        // (floor); depth band ceiling = 1.36 x memory
        let expected_second: Wad = 136357894736842105262_u128.into();
        assert_eq!(bounded, expected_second, "wrong second clamp");
        assert_eq!(guard.get_consecutive_clamps(yang), ConsecutiveClamps::Up(2), "wrong clamp counts #2");

        spy
            .assert_emitted(
                @array![
                    candidate_bounded_event(
                        guard,
                        yang,
                        candidate,
                        expected_first,
                        START_PRICE.into(),
                        Bound::SpeedBandEdge,
                        ConsecutiveClamps::Up(1),
                    ),
                    candidate_bounded_event(
                        guard,
                        yang,
                        candidate,
                        expected_second,
                        100263157894736842105_u128.into(),
                        Bound::DepthBandEdge,
                        ConsecutiveClamps::Up(2),
                    ),
                ],
            );
    }

    //
    // Case 2: walking pace under dissent
    //

    #[test]
    fn test_walking_pace_dissent() {
        let (shrine, guard, host, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), 100);
        common::advance_intervals(1);

        let mut spy = spy_events();
        let candidate: Wad = (10 * WAD_ONE).into();
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::Standard, YangAdapterClass::Native);

        // down_speed_limit 25% binds (75e18); the depth band's floor (20e18) does not
        assert_eq!(bounded, (75 * WAD_ONE).into(), "wrong dissent walk");
        // `Standard` never escalates the acceleration
        assert_eq!(guard.get_consecutive_clamps(yang), ConsecutiveClamps::Down(1), "wrong clamp counts");
        spy
            .assert_emitted(
                @array![
                    candidate_bounded_event(
                        guard,
                        yang,
                        candidate,
                        bounded,
                        START_PRICE.into(),
                        Bound::SpeedBandEdge,
                        ConsecutiveClamps::Down(1),
                    ),
                ],
            );
    }

    //
    // Case 3: the DownAccelerated fast lane doubles the down step per consecutive clamp
    //

    #[test]
    fn test_down_accelerated_collapse() {
        let (shrine, guard, host, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), 100);
        let candidate: Wad = WAD_ONE.into();

        // k = 0: base step 25%
        common::advance_intervals(1);
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::DownAccelerated, YangAdapterClass::Native);
        assert_eq!(bounded, (75 * WAD_ONE).into(), "wrong accelerated step 1");
        assert_eq!(guard.get_consecutive_clamps(yang), ConsecutiveClamps::DownAccelerated(1), "wrong clamp counts #1");
        store(shrine, yang, bounded);

        // k = 1: step doubles to 50%; the floor fully opens (80% x 2 capped at 100%)
        common::advance_intervals(1);
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::DownAccelerated, YangAdapterClass::Native);
        assert_eq!(bounded, 37500000000000000000_u128.into(), "wrong accelerated step 2");
        assert_eq!(guard.get_consecutive_clamps(yang), ConsecutiveClamps::DownAccelerated(2), "wrong clamp counts #2");
        store(shrine, yang, bounded);

        // k = 2: step 100% -> lower bound 0; the candidate is accepted and counters reset —
        // an accelerated -99% collapse fully priced in 3 updates (~90 min)
        common::advance_intervals(1);
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::DownAccelerated, YangAdapterClass::Native);
        assert_eq!(bounded, candidate, "wrong accelerated step 3");
        assert_eq!(guard.get_consecutive_clamps(yang), ConsecutiveClamps::None, "wrong clamp counts #3");
    }

    // The acceleration waits for the TWAP: a `DownAccelerated` candidate whose TWAP has not fallen a down step below
    // the trailing average walks — the base step per stored price, held by the depth band's floor — and each clamp
    // still counts, so the first update whose TWAP has fallen takes the step that the whole streak has earned
    #[test]
    fn test_down_accelerated_waits_for_twap() {
        let (shrine, guard, host, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), NATIVE_HISTORY);
        let candidate: Wad = WAD_ONE.into();
        let twap_candidate: Wad = START_PRICE.into();

        // five base steps of 25%, the floor at 20% of the trailing average still below them
        let mut expected: Wad = START_PRICE.into();
        let mut clamps: u32 = 0;
        while clamps != 5 {
            common::advance_intervals(1);
            let bounded: Wad = host
                .bound_with_twap(
                    yang, candidate, twap_candidate, BoundDirective::DownAccelerated, YangAdapterClass::Native,
                );
            expected = expected - wadray::rmul_rw((25 * RAY_PERCENT).into(), expected);
            clamps += 1;
            assert_eq!(bounded, expected, "not a walking step");
            assert_eq!(
                guard.get_consecutive_clamps(yang), ConsecutiveClamps::DownAccelerated(clamps), "clamp not counted",
            );
            store(shrine, yang, bounded);
        }

        // the sixth step would pass the floor, which holds
        common::advance_intervals(1);
        let held: Wad = host
            .bound_with_twap(
                yang, candidate, twap_candidate, BoundDirective::DownAccelerated, YangAdapterClass::Native,
            );
        assert(held > expected - wadray::rmul_rw((25 * RAY_PERCENT).into(), expected), 'floor did not hold');
        assert_eq!(guard.get_consecutive_clamps(yang), ConsecutiveClamps::DownAccelerated(6), "hold not counted");
        store(shrine, yang, held);

        // the TWAP falls with the candidate: the counted clamps open the step and the floor at once
        common::advance_intervals(1);
        let bounded: Wad = host
            .bound_with_twap(yang, candidate, candidate, BoundDirective::DownAccelerated, YangAdapterClass::Native);
        assert_eq!(bounded, candidate, "acceleration not applied");
    }

    // A Native yang with a full history at the start price and one accelerated clamp on its streak: a fall to
    // `candidate` whose TWAP stayed at the start price has walked one step. Returns the stored price
    fn arm_one_accelerated_clamp(
        shrine: IShrineDispatcher, host: IMockPriceGuardDispatcher, yang: ContractAddress, candidate: Wad,
    ) -> Wad {
        seed_flat(shrine, yang, START_PRICE.into(), NATIVE_HISTORY);
        common::advance_intervals(1);
        let walked: Wad = host
            .bound_with_twap(
                yang, candidate, START_PRICE.into(), BoundDirective::DownAccelerated, YangAdapterClass::Native,
            );
        store(shrine, yang, walked);

        walked
    }

    // The TWAP candidate below which a `DownAccelerated` fall of `yang` accelerates at the first update of the
    // current interval: one down step below the trailing average over the native window
    fn acceleration_threshold(shrine: IShrineDispatcher, yang: ContractAddress) -> Wad {
        let params: GuardParams = seer_utils::std_native_guard();
        let (_, cumulative_last, interval_last) = shrine.get_current_yang_price(yang);
        let window_start: u64 = get_block_timestamp() / TIME_INTERVAL - params.minimum_depth_band_intervals;
        let (_, cumulative_at_window_start) = shrine.get_yang_price(yang, window_start);
        let sum: u128 = (cumulative_last - cumulative_at_window_start).into();
        let trailing_average: Wad = (sum / (interval_last - window_start).into()).into();

        trailing_average - wadray::rmul_rw(params.down_speed_limit, trailing_average)
    }

    // The second fall of an armed streak, with the TWAP candidate `offset_below_threshold` under the threshold
    fn second_fall_at_threshold(offset_below_threshold: u128) -> Wad {
        let (shrine, _, host, yang) = setup();
        let candidate: Wad = WAD_ONE.into();
        arm_one_accelerated_clamp(shrine, host, yang, candidate);

        common::advance_intervals(1);
        let twap_candidate: Wad = acceleration_threshold(shrine, yang) - offset_below_threshold.into();
        host.bound_with_twap(yang, candidate, twap_candidate, BoundDirective::DownAccelerated, YangAdapterClass::Native)
    }

    // The acceleration opens strictly below the threshold: a TWAP exactly one down step below the trailing average
    // still walks, and one wei lower takes the doubled step with the floor opened
    #[test]
    fn test_acceleration_threshold_is_exclusive() {
        let walked: Wad = (75 * WAD_ONE).into();
        let base_step: Wad = walked - wadray::rmul_rw((25 * RAY_PERCENT).into(), walked);
        let doubled_step: Wad = walked - wadray::rmul_rw((50 * RAY_PERCENT).into(), walked);

        assert_eq!(second_fall_at_threshold(0), base_step, "accelerated at the threshold");
        assert_eq!(second_fall_at_threshold(1), doubled_step, "walked below the threshold");
    }

    // The Seer saturates a TWAP candidate that passes the Wad ceiling, and a saturated one is above every
    // threshold: the fall walks
    #[test]
    fn test_saturated_twap_candidate_walks() {
        let (shrine, guard, host, yang) = setup();
        let candidate: Wad = WAD_ONE.into();
        let walked: Wad = arm_one_accelerated_clamp(shrine, host, yang, candidate);

        common::advance_intervals(1);
        let bounded: Wad = host
            .bound_with_twap(
                yang, candidate, Bounded::<u128>::MAX.into(), BoundDirective::DownAccelerated, YangAdapterClass::Native,
            );
        assert_eq!(bounded, walked - wadray::rmul_rw((25 * RAY_PERCENT).into(), walked), "not a walking step");
        assert_eq!(guard.get_consecutive_clamps(yang), ConsecutiveClamps::DownAccelerated(2), "clamp not counted");
    }

    // Without a trailing average the last stored price stands in for it, so the threshold follows the price down:
    // a fall whose TWAP has not moved never accelerates, however long its streak
    #[test]
    fn test_acceleration_waits_for_twap_without_trailing_average() {
        let (shrine, guard, host, yang) = setup();
        let candidate: Wad = WAD_ONE.into();

        let mut expected: Wad = START_PRICE.into();
        let mut clamps: u32 = 0;
        while clamps != 4 {
            common::advance_intervals(1);
            let bounded: Wad = host
                .bound_with_twap(
                    yang, candidate, START_PRICE.into(), BoundDirective::DownAccelerated, YangAdapterClass::Native,
                );
            expected = expected - wadray::rmul_rw((25 * RAY_PERCENT).into(), expected);
            clamps += 1;
            assert_eq!(bounded, expected, "not a walking step");
            assert_eq!(
                guard.get_consecutive_clamps(yang), ConsecutiveClamps::DownAccelerated(clamps), "clamp not counted",
            );
            store(shrine, yang, bounded);
        }
    }

    // A confirmed update that replaces a frozen price compares the TWAP at the frozen price's scale. The frozen
    // price has since been scaled by a rebase of 10%, so the TWAP candidate arrives 10% larger too: one that is
    // above the threshold at the rebased scale but below it before the rebase must still walk
    fn replace_frozen_price_after_rebase(twap_offset_from_rebased_threshold: u128, below: bool) -> Wad {
        let (shrine, _, host, yang) = setup();
        let candidate: Wad = WAD_ONE.into();
        arm_one_accelerated_clamp(shrine, host, yang, candidate);

        common::advance_intervals(1);
        let threshold: u128 = acceleration_threshold(shrine, yang).into();
        let frozen: Wad = host
            .bound_with_twap(yang, candidate, START_PRICE.into(), BoundDirective::UpFrozen, YangAdapterClass::Native);
        let frozen: u128 = frozen.into();
        store(shrine, yang, (frozen / 10 * 11).into());

        let rebased_threshold: u128 = threshold / 10 * 11;
        let twap_candidate: u128 = if below {
            rebased_threshold - twap_offset_from_rebased_threshold
        } else {
            rebased_threshold + twap_offset_from_rebased_threshold
        };
        host
            .bound_with_twap(
                yang, candidate, twap_candidate.into(), BoundDirective::DownAccelerated, YangAdapterClass::Native,
            )
    }

    #[test]
    fn test_replacement_compares_twap_at_frozen_scale() {
        // the price before the frozen one was 75: the replacement walks to 56.25 or accelerates to 37.5, and either
        // carries the rebase
        let walked: Wad = (5625 * WAD_ONE / 100 / 10 * 11).into();
        let accelerated: Wad = (375 * WAD_ONE / 10 / 10 * 11).into();
        let rounding: u128 = 100;

        common::assert_equalish(
            replace_frozen_price_after_rebase(rounding, false), walked, rounding.into(), 'accelerated above threshold',
        );
        common::assert_equalish(
            replace_frozen_price_after_rebase(rounding, true), accelerated, rounding.into(), 'walked below threshold',
        );
    }

    //
    // Case 4: a disputed clamp pauses the acceleration streak
    //

    #[test]
    fn test_disputed_clamp_pauses_acceleration() {
        let (shrine, guard, host, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), 100);
        let candidate: Wad = (10 * WAD_ONE).into();

        common::advance_intervals(1);
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::DownAccelerated, YangAdapterClass::Native);
        assert_eq!(bounded, (75 * WAD_ONE).into(), "wrong step 1");
        assert_eq!(guard.get_consecutive_clamps(yang), ConsecutiveClamps::DownAccelerated(1), "wrong clamp counts #1");
        store(shrine, yang, bounded);

        // dissent down-clamp: base 25% step off 75e18, and the streak pauses with its accelerated count
        common::advance_intervals(1);
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::Standard, YangAdapterClass::Native);
        assert_eq!(bounded, 56250000000000000000_u128.into(), "wrong step 2");
        let paused = ConsecutiveClamps::DownAcceleratedPaused(
            DownAcceleratedPause { accelerated_clamps: 1, disputed_clamps: 1 },
        );
        assert_eq!(guard.get_consecutive_clamps(yang), paused, "wrong clamp counts #2");
        store(shrine, yang, bounded);

        // confirmed again: the count continues, one doubling to a 50% step off 56.25e18
        common::advance_intervals(1);
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::DownAccelerated, YangAdapterClass::Native);
        assert_eq!(bounded, 28125000000000000000_u128.into(), "wrong step 3");
        assert_eq!(guard.get_consecutive_clamps(yang), ConsecutiveClamps::DownAccelerated(2), "wrong clamp counts #3");
    }

    // The third disputed clamp in a row ends the paused streak, so the next confirmed clamp takes
    // the base step again
    #[test]
    fn test_disputed_clamps_end_acceleration() {
        let (shrine, guard, host, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), 100);
        let candidate: Wad = (10 * WAD_ONE).into();

        common::advance_intervals(1);
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::DownAccelerated, YangAdapterClass::Native);
        store(shrine, yang, bounded);

        // three walking-pace steps of 25% off 75e18, one of them under `UpFrozen`
        let disputed: Span<BoundDirective> = array![
            BoundDirective::Standard, BoundDirective::UpFrozen, BoundDirective::Standard,
        ]
            .span();
        let mut bounded: Wad = bounded;
        for directive in disputed {
            common::advance_intervals(1);
            bounded = host.bound(yang, candidate, *directive, YangAdapterClass::Native);
            store(shrine, yang, bounded);
        }
        assert_eq!(bounded, 31640625000000000000_u128.into(), "wrong walking pace");
        let ended = ConsecutiveClamps::Down(price_guard_component::DISPUTED_CLAMPS_ENDING_ACCELERATION);
        assert_eq!(guard.get_consecutive_clamps(yang), ended, "streak not ended");

        common::advance_intervals(1);
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::DownAccelerated, YangAdapterClass::Native);
        assert_eq!(bounded, 23730468750000000000_u128.into(), "wrong base step");
        assert_eq!(guard.get_consecutive_clamps(yang), ConsecutiveClamps::DownAccelerated(1), "wrong clamp counts");
    }

    //
    // Case 5: degraded — upward moves frozen, downward drift allowed at walking pace
    //

    #[test]
    fn test_degraded_freezes_up() {
        let (shrine, guard, host, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), NATIVE_HISTORY);

        common::advance_intervals(1);
        let mut spy = spy_events();
        let candidate: Wad = (300 * WAD_ONE).into();
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::UpFrozen, YangAdapterClass::Native);
        // stores the last price exactly
        assert_eq!(bounded, START_PRICE.into(), "wrong degraded freeze");
        spy
            .assert_emitted(
                @array![
                    candidate_bounded_event(
                        guard,
                        yang,
                        candidate,
                        START_PRICE.into(),
                        START_PRICE.into(),
                        Bound::LastPrice,
                        ConsecutiveClamps::Up(1),
                    ),
                ],
            );
        // downward drift is allowed, at walking pace (no store in between: the same
        // 100e18 baseline serves all three directive outcomes)
        let bounded: Wad = host.bound(yang, (70 * WAD_ONE).into(), BoundDirective::UpFrozen, YangAdapterClass::Native);
        assert_eq!(bounded, (75 * WAD_ONE).into(), "wrong degraded walk");

        let bounded: Wad = host.bound(yang, (80 * WAD_ONE).into(), BoundDirective::UpFrozen, YangAdapterClass::Native);
        assert_eq!(bounded, (80 * WAD_ONE).into(), "wrong degraded accept");
    }

    //
    // Case 6: bookmark fallback — young history and exhausted tail walks never panic, and hold rises
    //

    #[test]
    fn test_bookmark_fallback() {
        let (_shrine, guard, host, yang) = setup();
        // only the seed price from add_yang exists

        // add_yang seeds the start price at the previous interval, so the guard already runs one
        // interval after the only stored price (n = 1). The lookback finds no history to average,
        // so the rise is held at the last stored price, which also stands in for the average
        let mut spy = spy_events();
        let candidate: Wad = (300 * WAD_ONE).into();
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::Standard, YangAdapterClass::Native);
        assert_eq!(bounded, START_PRICE.into(), "rise not held without history");
        spy
            .assert_emitted(
                @array![
                    candidate_bounded_event(
                        guard,
                        yang,
                        candidate,
                        START_PRICE.into(),
                        START_PRICE.into(),
                        Bound::LastPrice,
                        ConsecutiveClamps::Up(1),
                    ),
                ],
            );

        // a fall still walks from the last stored price
        let bounded: Wad = host.bound(yang, WAD_ONE.into(), BoundDirective::Standard, YangAdapterClass::Native);
        assert_eq!(bounded, (75 * WAD_ONE).into(), "fall not walked without history");

        // once a whole native window passes with no stored price, the window averages to the last
        // stored price, which the Shrine fills it with: the speed band goes vacuous (n capped), and
        // the depth band's ceiling over that average binds
        common::advance_intervals(192);
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::Standard, YangAdapterClass::Native);
        assert_eq!(bounded, (138 * WAD_ONE).into(), "wrong stale-history clamp");
    }

    //
    // Case 7: tail walk across a gap — memory averages over the lengthened span
    //

    #[test]
    fn test_tail_walk_across_gap() {
        let (shrine, guard, host, yang) = setup();
        // 5 intervals at 200e18, a 10-interval gap, then 90 intervals at 100e18;
        // the memory anchor target (now - 96) lands inside the gap and the walk finds the
        // 200e18-era slot, averaging (10 x 200e18 + 90 x 100e18) / 100 = 110e18
        seed_flat(shrine, yang, (200 * WAD_ONE).into(), 5);
        common::advance_intervals(10);
        seed_flat(shrine, yang, START_PRICE.into(), 90);
        common::advance_intervals(1);

        let mut spy = spy_events();
        let candidate: Wad = (300 * WAD_ONE).into();
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::Standard, YangAdapterClass::Independent);

        let expected_memory: Wad = (110 * WAD_ONE).into();
        let expected: Wad = (125 * WAD_ONE).into(); // speed band binds under the depth band's 149.6e18
        assert_eq!(bounded, expected, "wrong gap clamp");
        spy
            .assert_emitted(
                @array![
                    candidate_bounded_event(
                        guard,
                        yang,
                        candidate,
                        expected,
                        expected_memory,
                        Bound::SpeedBandEdge,
                        ConsecutiveClamps::Up(1),
                    ),
                ],
            );
    }

    // A gap longer than the lookback leaves no history in reach while the window's start lies in it:
    // rises are held at the last stored price instead of compounding under a ceiling re-centred on
    // every stored price, falls still walk, and the bands return once the start leaves the gap
    #[test]
    fn test_gap_past_lookback_holds_rises() {
        let (shrine, guard, host, yang) = setup();
        // the shortest window and lookback keep the history short: W = 48, a lookback of 1
        let params = GuardParams {
            minimum_depth_band_intervals: price_guard_component::MINIMUM_DEPTH_BAND_INTERVALS_LOWER_BOUND,
            max_lookback_intervals: 1,
            ..seer_utils::std_native_guard(),
        };
        guard.set_guard_params(YangAdapterClass::Native, params);

        // flat history, a 4-interval gap, then 44 stored intervals: the next update's window starts
        // just behind the gap, and the three after it start inside it with the interval below empty
        seed_flat(shrine, yang, START_PRICE.into(), 60);
        common::advance_intervals(4);
        seed_flat(shrine, yang, START_PRICE.into(), 44);

        let candidate: Wad = (5000 * WAD_ONE).into();
        let ceiling: Wad = (138 * WAD_ONE).into();
        common::advance_intervals(1);
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::DownAccelerated, YangAdapterClass::Native);
        assert_eq!(bounded, ceiling, "wrong ceiling before window");
        store(shrine, yang, bounded);

        let mut spy = spy_events();
        let mut held_updates: u32 = 0;
        while held_updates != 3 {
            common::advance_intervals(1);
            let bounded: Wad = host.bound(yang, candidate, BoundDirective::DownAccelerated, YangAdapterClass::Native);
            assert_eq!(bounded, ceiling, "rise not held without history");

            // a fall still walks from the last stored price: 25% off 138e18
            let fallen: Wad = host.bound(yang, WAD_ONE.into(), BoundDirective::Standard, YangAdapterClass::Native);
            assert_eq!(fallen, 103500000000000000000_u128.into(), "fall not walked without history");

            store(shrine, yang, bounded);
            held_updates += 1;
        }
        spy
            .assert_emitted(
                @array![
                    candidate_bounded_event(
                        guard, yang, candidate, ceiling, ceiling, Bound::LastPrice, ConsecutiveClamps::Up(2),
                    ),
                ],
            );

        common::advance_intervals(1);
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::DownAccelerated, YangAdapterClass::Native);
        // the window now reaches past the gap onto the held 138s, so the ceiling
        // re-centres on the average of the flats and the held prices (~103.24, x1.38 over
        // it): 142.463 measured, pinned at the whole 142 within half a wad unit
        let expected: Wad = (142 * WAD_ONE).into();
        let error_margin: Wad = (WAD_ONE / 2).into();
        common::assert_equalish(bounded, expected, error_margin, 'wrong ceiling after window');
    }

    // The shipped lookback of 96 bridges a gap of at most 96 empty intervals: once prices resume, the
    // update whose window's start lies in the gap finds the last price before it at the walk's far edge,
    // 96 slots below, and the memory lengthens across the gap instead of disappearing
    #[test]
    fn test_gap_at_lookback_bridges() {
        let (shrine, guard, host, yang) = setup();
        // the shipped lookback sits at the cap of its sanity range, which is what bridges a two-day gap
        let params: GuardParams = seer_utils::std_native_guard();
        assert(
            params.max_lookback_intervals == price_guard_component::MAX_LOOKBACK_INTERVALS,
            'shipped lookback not at its cap',
        );

        seed_flat(shrine, yang, START_PRICE.into(), 60);
        // a 96-interval gap, then 48 resumed prices: the window's start of the last update lies in the
        // gap, with the last price before it 96 slots below — the walk's far edge
        common::advance_intervals(params.max_lookback_intervals);
        seed_flat(shrine, yang, START_PRICE.into(), 48);
        common::advance_intervals(params.minimum_depth_band_intervals - 48);

        let candidate: Wad = (5000 * WAD_ONE).into();
        let mut spy = spy_events();
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::DownAccelerated, YangAdapterClass::Native);
        assert_eq!(bounded, (138 * WAD_ONE).into(), "lookback-length gap not bridged");
        spy
            .assert_emitted(
                @array![
                    candidate_bounded_event(
                        guard,
                        yang,
                        candidate,
                        (138 * WAD_ONE).into(),
                        START_PRICE.into(),
                        Bound::DepthBandEdge,
                        ConsecutiveClamps::Up(1),
                    ),
                ],
            );
    }

    // One interval more and the last price before the gap lies 97 slots below the window's start, past
    // the walk's reach: no average exists, and the rise is held at the last stored price
    #[test]
    fn test_gap_one_past_lookback_holds() {
        let (shrine, _guard, host, yang) = setup();
        let params: GuardParams = seer_utils::std_native_guard();

        seed_flat(shrine, yang, START_PRICE.into(), 60);
        // one interval more of gap: the window's start lies in the gap with the last price before it 97
        // slots below, past the walk's reach, and the first resumed price above it — no average exists,
        // and the rise is held at the last stored price
        common::advance_intervals(params.max_lookback_intervals + 1);
        seed_flat(shrine, yang, START_PRICE.into(), 48);
        common::advance_intervals(params.minimum_depth_band_intervals - 48);

        let candidate: Wad = (5000 * WAD_ONE).into();
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::DownAccelerated, YangAdapterClass::Native);
        assert_eq!(bounded, START_PRICE.into(), "rise not held past the lookback");
    }

    //
    // Case 8: the up speed band's elapsed-interval multiplier is capped — the depth band is the binding layer
    //

    #[test]
    fn test_rate_of_change_cap_interval_cap() {
        let (shrine, guard, host, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), NATIVE_HISTORY);
        // 60 intervals without updates: n caps at 48
        common::advance_intervals(60);

        let mut spy = spy_events();
        // the rate-of-change cap allows x25 (2500e18); the 1.38x depth band ceiling over the flat
        // memory binds
        let bounded: Wad = host
            .bound(yang, (5000 * WAD_ONE).into(), BoundDirective::DownAccelerated, YangAdapterClass::Native);
        assert_eq!(bounded, (138 * WAD_ONE).into(), "wrong capped up");
        spy
            .assert_emitted(
                @array![
                    candidate_bounded_event(
                        guard,
                        yang,
                        (5000 * WAD_ONE).into(),
                        (138 * WAD_ONE).into(),
                        START_PRICE.into(),
                        Bound::DepthBandEdge,
                        ConsecutiveClamps::Up(1),
                    ),
                ],
            );
    }

    //
    // Case 8b: the down speed band is per stored price — a quiet stretch does not widen a fall
    //

    // Four intervals with no stored price would have opened a per-interval band to the depth band's
    // floor (4 x 25%); a disputed fall still takes one walking-pace step
    #[test]
    fn test_quiet_intervals_do_not_widen_disputed_fall() {
        let (shrine, _guard, host, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), NATIVE_HISTORY);
        common::advance_intervals(4);

        // no store in between, so both directives bound from the same last price
        let candidate: Wad = WAD_ONE.into();
        let step: Wad = (75 * WAD_ONE).into();
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::Standard, YangAdapterClass::Native);
        assert_eq!(bounded, step, "standard fall widened");
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::UpFrozen, YangAdapterClass::Native);
        assert_eq!(bounded, step, "up-frozen fall widened");
    }

    // The fast lane doubles per stored price: a confirmed collapse priced by an update every fourth
    // interval takes the same three steps as one priced every interval (`test_down_accelerated_collapse`)
    #[test]
    fn test_confirmed_collapse_pace_independent_of_cadence() {
        let (shrine, guard, host, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), NATIVE_HISTORY);
        let candidate: Wad = WAD_ONE.into();

        let steps: Span<Wad> = array![(75 * WAD_ONE).into(), 37500000000000000000_u128.into(), candidate].span();
        for step in steps {
            common::advance_intervals(4);
            let bounded: Wad = host.bound(yang, candidate, BoundDirective::DownAccelerated, YangAdapterClass::Native);
            assert_eq!(bounded, *step, "fast lane widened");
            store(shrine, yang, bounded);
        }
        assert_eq!(guard.get_consecutive_clamps(yang), ConsecutiveClamps::None, "collapse not accepted");
    }

    //
    // Interval idempotence: a guarded call in an already-priced interval holds the price
    //

    #[test]
    fn test_same_interval_guarded_repeat_holds() {
        let (shrine, guard, host, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), 100);
        // the last seed stored a price for the CURRENT interval: any guarded candidate
        // now returns it unchanged, counting no clamps in either direction
        let bounded: Wad = host
            .bound(yang, (300 * WAD_ONE).into(), BoundDirective::DownAccelerated, YangAdapterClass::Native);
        assert_eq!(bounded, START_PRICE.into(), "repeat should hold up");
        let bounded: Wad = host.bound(yang, WAD_ONE.into(), BoundDirective::DownAccelerated, YangAdapterClass::Native);
        assert_eq!(bounded, START_PRICE.into(), "repeat should hold down");
        assert_eq!(guard.get_consecutive_clamps(yang), ConsecutiveClamps::None, "repeat should not clamp");
    }

    //
    // A confirmed update replaces a price bounded under `UpFrozen` in the same interval
    //

    // A forced divergent read ahead of each confirmed one changes nothing: the confirmed update
    // bounds its candidate from the state the frozen price was bounded from, so the collapse of
    // `test_down_accelerated_collapse` is priced at the same pace
    #[test]
    fn test_confirmed_update_replaces_up_frozen_bound() {
        let (shrine, guard, host, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), 100);
        let candidate: Wad = WAD_ONE.into();

        let confirmed_prices: Span<Wad> = array![(75 * WAD_ONE).into(), 37500000000000000000_u128.into(), candidate]
            .span();
        let confirmed_streaks: Span<ConsecutiveClamps> = array![
            ConsecutiveClamps::DownAccelerated(1), ConsecutiveClamps::DownAccelerated(2), ConsecutiveClamps::None,
        ]
            .span();
        let mut step: u32 = 0;
        while step != confirmed_prices.len() {
            common::advance_intervals(1);
            let frozen: Wad = host.bound(yang, candidate, BoundDirective::UpFrozen, YangAdapterClass::Native);
            store(shrine, yang, frozen);

            let bounded: Wad = host.bound(yang, candidate, BoundDirective::DownAccelerated, YangAdapterClass::Native);
            store(shrine, yang, bounded);

            assert_eq!(bounded, *confirmed_prices.at(step), "not priced as confirmed");
            assert_eq!(guard.get_consecutive_clamps(yang), *confirmed_streaks.at(step), "wrong clamp counts");
            step += 1;
        }
    }

    // The replacement releases a frozen upside to the bands, once: its result is held like any
    // confirmed bound
    #[test]
    fn test_up_frozen_bound_replaced_once() {
        let (shrine, _guard, host, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), NATIVE_HISTORY);
        common::advance_intervals(1);
        let candidate: Wad = (150 * WAD_ONE).into();

        let frozen: Wad = host.bound(yang, candidate, BoundDirective::UpFrozen, YangAdapterClass::Native);
        assert_eq!(frozen, START_PRICE.into(), "upside not frozen");
        store(shrine, yang, frozen);

        // the native depth band's ceiling (+38% of the flat memory) binds under the +50% speed band
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::DownAccelerated, YangAdapterClass::Native);
        assert_eq!(bounded, (138 * WAD_ONE).into(), "upside not released");
        store(shrine, yang, bounded);

        let repeat: Wad = host
            .bound(yang, (200 * WAD_ONE).into(), BoundDirective::DownAccelerated, YangAdapterClass::Native);
        assert_eq!(repeat, bounded, "replacement not held #1");
        let repeat: Wad = host.bound(yang, candidate, BoundDirective::UpFrozen, YangAdapterClass::Native);
        assert_eq!(repeat, bounded, "replacement not held #2");
    }

    // A frozen price's state lapses with its interval: a confirmed price stored in a later interval
    // is held, not bounded again from the earlier state
    #[test]
    fn test_up_frozen_bound_lapses_with_its_interval() {
        let (shrine, _guard, host, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), NATIVE_HISTORY);
        common::advance_intervals(1);

        let frozen: Wad = host.bound(yang, (150 * WAD_ONE).into(), BoundDirective::UpFrozen, YangAdapterClass::Native);
        store(shrine, yang, frozen);

        common::advance_intervals(1);
        let accepted: Wad = (110 * WAD_ONE).into();
        let bounded: Wad = host.bound(yang, accepted, BoundDirective::DownAccelerated, YangAdapterClass::Native);
        assert_eq!(bounded, accepted, "wrong confirmed price");
        store(shrine, yang, bounded);

        let repeat: Wad = host
            .bound(yang, (200 * WAD_ONE).into(), BoundDirective::DownAccelerated, YangAdapterClass::Native);
        assert_eq!(repeat, accepted, "lapsed bound replaced");
    }

    // A third disputed clamp in a row ends a paused streak only if it stands: a confirmed update
    // later in its interval takes the streak that the frozen price was bounded from and resumes it
    #[test]
    fn test_confirmed_update_resumes_streak_ended_by_up_frozen_bound() {
        let (shrine, guard, host, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), 100);
        let candidate: Wad = (10 * WAD_ONE).into();

        common::advance_intervals(1);
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::DownAccelerated, YangAdapterClass::Native);
        store(shrine, yang, bounded);

        // two disputed clamps pause the streak at 42.1875e18
        let mut disputed_clamps: u32 = 0;
        while disputed_clamps != 2 {
            common::advance_intervals(1);
            let bounded: Wad = host.bound(yang, candidate, BoundDirective::UpFrozen, YangAdapterClass::Native);
            store(shrine, yang, bounded);
            disputed_clamps += 1;
        }

        common::advance_intervals(1);
        let frozen: Wad = host.bound(yang, candidate, BoundDirective::UpFrozen, YangAdapterClass::Native);
        let ended = ConsecutiveClamps::Down(price_guard_component::DISPUTED_CLAMPS_ENDING_ACCELERATION);
        assert_eq!(guard.get_consecutive_clamps(yang), ended, "streak not ended");
        store(shrine, yang, frozen);

        // one doubling: a 50% step off 42.1875e18
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::DownAccelerated, YangAdapterClass::Native);
        assert_eq!(bounded, 21093750000000000000_u128.into(), "streak not resumed");
        assert_eq!(guard.get_consecutive_clamps(yang), ConsecutiveClamps::DownAccelerated(2), "wrong clamp counts");
    }

    // The Shrine accepts a zero price from its other callers, and a frozen price cannot be replaced
    // at the scale of one: a confirmed update holds a zero price stored over a frozen price, and
    // then a price stored over the zero frozen price of the next interval
    #[test]
    fn test_up_frozen_bound_not_replaced_at_zero_price() {
        let (shrine, _guard, host, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), 100);
        let candidate: Wad = (150 * WAD_ONE).into();

        common::advance_intervals(1);
        let frozen: Wad = host.bound(yang, candidate, BoundDirective::UpFrozen, YangAdapterClass::Native);
        store(shrine, yang, frozen);
        store(shrine, yang, Zero::zero());
        let held: Wad = host.bound(yang, candidate, BoundDirective::DownAccelerated, YangAdapterClass::Native);
        assert(held.is_zero(), 'zero price not held');

        // the upside is frozen at the zero price
        common::advance_intervals(1);
        let frozen: Wad = host.bound(yang, candidate, BoundDirective::UpFrozen, YangAdapterClass::Native);
        assert(frozen.is_zero(), 'upside not frozen');
        store(shrine, yang, frozen);
        let restored: Wad = START_PRICE.into();
        store(shrine, yang, restored);
        let held: Wad = host.bound(yang, candidate, BoundDirective::DownAccelerated, YangAdapterClass::Native);
        assert_eq!(held, restored, "restored price not held");
    }

    //
    // Case 9: parameter validation
    //

    fn set_bad_params(params: GuardParams) {
        let (_, guard, _, _) = setup();
        guard.set_guard_params(YangAdapterClass::Native, params);
    }

    #[test]
    #[should_panic(expected: 'PG: Param out of bounds')]
    fn test_up_speed_limit_too_low() {
        let mut params = seer_utils::std_native_guard();
        params.up_speed_limit = (4 * RAY_PERCENT).into();
        set_bad_params(params);
    }

    #[test]
    #[should_panic(expected: 'PG: Param out of bounds')]
    fn test_up_speed_limit_too_high() {
        let mut params = seer_utils::std_native_guard();
        params.up_speed_limit = (101 * RAY_PERCENT).into();
        set_bad_params(params);
    }

    #[test]
    #[should_panic(expected: 'PG: Param out of bounds')]
    fn test_down_speed_limit_too_low() {
        let mut params = seer_utils::std_native_guard();
        params.down_speed_limit = (4 * RAY_PERCENT).into();
        set_bad_params(params);
    }

    #[test]
    #[should_panic(expected: 'PG: Param out of bounds')]
    fn test_down_speed_limit_too_high() {
        let mut params = seer_utils::std_native_guard();
        params.down_speed_limit = (101 * RAY_PERCENT).into();
        set_bad_params(params);
    }

    #[test]
    #[should_panic(expected: 'PG: Param out of bounds')]
    fn test_depth_band_ceiling_too_low() {
        let mut params = seer_utils::std_native_guard();
        params.depth_band_ceiling = (24 * RAY_PERCENT).into();
        set_bad_params(params);
    }

    #[test]
    #[should_panic(expected: 'PG: Param out of bounds')]
    fn test_depth_band_ceiling_too_high() {
        let mut params = seer_utils::std_native_guard();
        params.depth_band_ceiling = (201 * RAY_PERCENT).into();
        set_bad_params(params);
    }

    #[test]
    #[should_panic(expected: 'PG: Param out of bounds')]
    fn test_depth_band_floor_too_low() {
        let mut params = seer_utils::std_native_guard();
        params.depth_band_floor = (49 * RAY_PERCENT).into();
        set_bad_params(params);
    }

    #[test]
    #[should_panic(expected: 'PG: Param out of bounds')]
    fn test_depth_band_floor_too_high() {
        let mut params = seer_utils::std_native_guard();
        params.depth_band_floor = (96 * RAY_PERCENT).into();
        set_bad_params(params);
    }

    #[test]
    #[should_panic(expected: 'PG: Param out of bounds')]
    fn test_minimum_depth_band_intervals_too_low() {
        let mut params = seer_utils::std_native_guard();
        params.minimum_depth_band_intervals = 47;
        set_bad_params(params);
    }

    #[test]
    #[should_panic(expected: 'PG: Param out of bounds')]
    fn test_minimum_depth_band_intervals_too_high() {
        let mut params = seer_utils::std_native_guard();
        params.minimum_depth_band_intervals = 673;
        set_bad_params(params);
    }

    #[test]
    #[should_panic(expected: 'PG: Param out of bounds')]
    fn test_max_lookback_intervals_too_low() {
        let mut params = seer_utils::std_native_guard();
        params.max_lookback_intervals = 0;
        set_bad_params(params);
    }

    #[test]
    #[should_panic(expected: 'PG: Param out of bounds')]
    fn test_max_lookback_intervals_too_high() {
        let mut params = seer_utils::std_native_guard();
        params.max_lookback_intervals = 97;
        set_bad_params(params);
    }

    #[test]
    #[should_panic(expected: 'PG: Invalid class')]
    fn test_set_params_invalid_class() {
        let (_, guard, _, _) = setup();
        guard.set_guard_params(YangAdapterClass::None, seer_utils::std_native_guard());
    }

    #[test]
    #[should_panic(expected: 'PG: Invalid class')]
    fn test_get_params_invalid_class() {
        let (_, guard, _, _) = setup();
        guard.get_guard_params(YangAdapterClass::None);
    }

    //
    // Case 10: counter hygiene — inside-accepts and reset_consecutive_clamps zero the counters
    //

    #[test]
    fn test_consecutive_clamps_reset() {
        let (shrine, guard, host, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), NATIVE_HISTORY);

        common::advance_intervals(1);
        host.bound(yang, (300 * WAD_ONE).into(), BoundDirective::DownAccelerated, YangAdapterClass::Native);
        assert_eq!(guard.get_consecutive_clamps(yang), ConsecutiveClamps::Up(1), "wrong clamp counts #1");

        // inside accept resets
        host.bound(yang, (110 * WAD_ONE).into(), BoundDirective::DownAccelerated, YangAdapterClass::Native);
        assert_eq!(guard.get_consecutive_clamps(yang), ConsecutiveClamps::None, "wrong clamp counts #2");

        host.bound(yang, (300 * WAD_ONE).into(), BoundDirective::DownAccelerated, YangAdapterClass::Native);
        assert_eq!(guard.get_consecutive_clamps(yang), ConsecutiveClamps::Up(1), "wrong clamp counts #3");

        // explicit reset (the host's Exempt path)
        host.reset_consecutive_clamps(yang);
        assert_eq!(guard.get_consecutive_clamps(yang), ConsecutiveClamps::None, "wrong clamp counts #4");
    }

    //
    // Case 11: per-class parameter routing
    //

    #[test]
    fn test_class_separation() {
        let (shrine, guard, host, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), NATIVE_HISTORY);
        common::advance_intervals(1);

        let candidate: Wad = (300 * WAD_ONE).into();
        let independent_bounded: Wad = host
            .bound(yang, candidate, BoundDirective::Standard, YangAdapterClass::Independent);
        assert_eq!(independent_bounded, (125 * WAD_ONE).into(), "wrong independent clamp");

        // native: the 50% rate-of-change cap allows 150e18, but the 1.38x depth band
        // ceiling over the flat memory binds first
        let native_bounded: Wad = host.bound(yang, candidate, BoundDirective::Standard, YangAdapterClass::Native);
        assert_eq!(native_bounded, (138 * WAD_ONE).into(), "wrong native clamp");

        assert_eq!(
            guard.get_guard_params(YangAdapterClass::Independent),
            seer_utils::std_independent_guard(),
            "wrong ind params",
        );
        assert_eq!(
            guard.get_guard_params(YangAdapterClass::Native), seer_utils::std_native_guard(), "wrong native params",
        );
    }

    // Every bound is inclusive: a parameter set entirely at the lower bounds, and one
    // entirely at the upper bounds, are accepted, stored, and announced
    #[test]
    fn test_set_params_inclusive_bounds() {
        let (_, guard, _, _) = setup();
        let lower = GuardParams {
            up_speed_limit: price_guard_component::SPEED_LIMIT_LOWER_BOUND.into(),
            down_speed_limit: price_guard_component::SPEED_LIMIT_LOWER_BOUND.into(),
            depth_band_ceiling: price_guard_component::DEPTH_BAND_CEILING_LOWER_BOUND.into(),
            depth_band_floor: price_guard_component::DEPTH_BAND_FLOOR_LOWER_BOUND.into(),
            minimum_depth_band_intervals: price_guard_component::MINIMUM_DEPTH_BAND_INTERVALS_LOWER_BOUND,
            max_lookback_intervals: 1,
        };
        let upper = GuardParams {
            up_speed_limit: price_guard_component::SPEED_LIMIT_UPPER_BOUND.into(),
            down_speed_limit: price_guard_component::SPEED_LIMIT_UPPER_BOUND.into(),
            depth_band_ceiling: price_guard_component::DEPTH_BAND_CEILING_UPPER_BOUND.into(),
            depth_band_floor: price_guard_component::DEPTH_BAND_FLOOR_UPPER_BOUND.into(),
            minimum_depth_band_intervals: price_guard_component::MINIMUM_DEPTH_BAND_INTERVALS_UPPER_BOUND,
            max_lookback_intervals: price_guard_component::MAX_LOOKBACK_INTERVALS,
        };
        let mut spy = spy_events();

        guard.set_guard_params(YangAdapterClass::Independent, lower);
        guard.set_guard_params(YangAdapterClass::Native, upper);

        assert_eq!(guard.get_guard_params(YangAdapterClass::Independent), lower, "lower bounds not stored");
        assert_eq!(guard.get_guard_params(YangAdapterClass::Native), upper, "upper bounds not stored");
        spy
            .assert_emitted(
                @array![
                    guard_params_updated_event(guard, YangAdapterClass::Independent, lower),
                    guard_params_updated_event(guard, YangAdapterClass::Native, upper),
                ],
            );
    }

    // The elapsed-interval multiplier saturates at MAX_SPEED_BAND_INTERVALS: with a 5%
    // up cap and a depth band too wide to bind, a 60-interval gap scales the step by 48, not 60
    #[test]
    fn test_rate_of_change_cap_interval_saturation() {
        let (shrine, guard, host, yang) = setup();
        let params = GuardParams {
            up_speed_limit: price_guard_component::SPEED_LIMIT_LOWER_BOUND.into(),
            depth_band_ceiling: price_guard_component::DEPTH_BAND_CEILING_UPPER_BOUND.into(),
            ..seer_utils::std_independent_guard(),
        };
        guard.set_guard_params(YangAdapterClass::Independent, params);
        seed_flat(shrine, yang, START_PRICE.into(), 100);

        // a lower stored price, still inside the depth band, so the 3x ceiling over the ~98e18
        // memory sits far above the rate-capped step
        common::advance_intervals(1);
        store(shrine, yang, (30 * WAD_ONE).into());
        common::advance_intervals(60);

        let bounded: Wad = host
            .bound(yang, (1000 * WAD_ONE).into(), BoundDirective::Standard, YangAdapterClass::Independent);
        // 30e18 x (1 + 5% x 48) = 102e18; an uncapped n = 60 would give 120e18
        assert_eq!(bounded, (102 * WAD_ONE).into(), "n not capped at 48");
    }

    // The acceleration multiplier saturates at 2^MAX_ACCELERATION_DOUBLINGS: with a 5% down
    // cap the steps go 5%, 10%, 20%, 40%, 80%, and the sixth consecutive clamp stays at 80%
    // (an uncapped 2^5 multiplier would open the bound fully and admit the candidate)
    #[test]
    fn test_acceleration_doublings_saturation() {
        let (shrine, guard, host, yang) = setup();
        let params = GuardParams {
            down_speed_limit: price_guard_component::SPEED_LIMIT_LOWER_BOUND.into(),
            depth_band_floor: price_guard_component::DEPTH_BAND_FLOOR_LOWER_BOUND.into(),
            ..seer_utils::std_native_guard(),
        };
        guard.set_guard_params(YangAdapterClass::Native, params);
        seed_flat(shrine, yang, START_PRICE.into(), 100);

        let candidate: Wad = 1_u128.into();
        let expected_steps: Span<u128> = array![
            95000000000000000000,
            85500000000000000000,
            68400000000000000000,
            41040000000000000000,
            8208000000000000000,
            1641600000000000000,
        ]
            .span();
        for expected in expected_steps {
            common::advance_intervals(1);
            let bounded: Wad = host.bound(yang, candidate, BoundDirective::DownAccelerated, YangAdapterClass::Native);
            assert_eq!(bounded, (*expected).into(), "wrong accelerated step");
            store(shrine, yang, bounded);
        }
        assert_eq!(guard.get_consecutive_clamps(yang), ConsecutiveClamps::DownAccelerated(6), "wrong clamp counts");
    }

    //
    // Case 12: catch-up convergence — a persistent market move is fully priced in bounded
    // time and never deadlocks (design §4.5, §12)
    //

    #[test]
    fn test_catch_up_convergence_independent() {
        let (shrine, guard, host, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), 100);
        common::advance_intervals(1);

        // a persistent +50% move rides the ceiling drift: at the shipped Independent
        // params (+36% ceiling, 96-interval memory = x1.2/day) it is fully priced in
        // 25 intervals — clamped throughout, then accepted with the streak reset
        let candidate: Wad = (150 * WAD_ONE).into();
        let mut bounded: Wad = host.bound(yang, candidate, BoundDirective::Standard, YangAdapterClass::Independent);
        assert_eq!(bounded, (125 * WAD_ONE).into(), "wrong first step");

        let mut i: u64 = 1;
        while bounded != candidate {
            store(shrine, yang, bounded);
            common::advance_intervals(1);
            bounded = host.bound(yang, candidate, BoundDirective::Standard, YangAdapterClass::Independent);
            i += 1;
            assert(i < 40, 'catch-up did not converge');
        }

        assert_eq!(i, 25, "wrong convergence count");
        assert_eq!(guard.get_consecutive_clamps(yang), ConsecutiveClamps::None, "clamps not reset on accept");
    }

    #[test]
    fn test_catch_up_convergence_native_single_step() {
        let (shrine, guard, host, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), NATIVE_HISTORY);
        common::advance_intervals(1);

        // a +30% persistent move sits below both the Native 50% rate-of-change cap and
        // the +38% depth band ceiling: admitted outright, zero clamps
        let candidate: Wad = (130 * WAD_ONE).into();
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::Standard, YangAdapterClass::Native);
        assert_eq!(bounded, candidate, "native move should be admitted");
        assert_eq!(guard.get_consecutive_clamps(yang), ConsecutiveClamps::None, "clamps not reset");
    }

    //
    // Case 13: no autonomous fast path — a calm, stable, live elevated candidate held for
    // days moves the stored price no faster than the depth band's drift (design §4.5, §12)
    //

    #[test]
    fn test_no_autonomous_fast_path() {
        let (shrine, _guard, host, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), 96);

        // a persistent 10x candidate, every interval, on the Standard (dissent) path
        let candidate: Wad = (1000 * WAD_ONE).into();
        let mut published: Wad = START_PRICE.into();
        let mut checkpoint: Wad = START_PRICE.into();
        let mut i: u64 = 0;
        while i != 96 {
            common::advance_intervals(1);
            let previous: Wad = published;
            published = host.bound(yang, candidate, BoundDirective::Standard, YangAdapterClass::Independent);

            // strictly monotone drift (no deadlock), never the candidate itself
            assert(published > previous, 'drift stalled');
            assert(published < candidate, 'fast path admitted');

            // day-scale checkpoints, each pinned at its measured drift rounded to a whole
            // percent: the first day steps down from the 1.25x per-interval speed cap as the
            // flat history departs the window (x1.497 measured), the second is held back
            // while the first day's ramp fills the two-day average (x1.135), and the third
            // rides the fully-ramped memory toward the x1.38/day pace the depth-band
            // ceiling sustains (x1.403). Each margin covers its day's rounding error with
            // slack; the second day's 0.499% is the widest, so it takes a full percent
            store(shrine, yang, published);
            i += 1;
            if i == 24 || i == 48 || i == 96 {
                let daily_drift: wadray::Ray = wadray::rdiv_ww(published, checkpoint);
                let (expected, error_margin): (wadray::Ray, wadray::Ray) = if i == 24 {
                    ((150 * RAY_PERCENT).into(), (RAY_PERCENT / 2).into())
                } else if i == 48 {
                    ((113 * RAY_PERCENT).into(), RAY_PERCENT.into())
                } else {
                    ((140 * RAY_PERCENT).into(), (RAY_PERCENT / 2).into())
                };
                common::assert_equalish(daily_drift, expected, error_margin, 'daily drift bound');
                assert(published > checkpoint, 'checkpoint not monotone');
                checkpoint = published;
            }
        }

        // after two memory windows of pinning, the price is still nowhere near the
        // candidate: containment, not tracking
        assert(published < (260 * WAD_ONE).into(), 'containment lost');
        assert(published > (150 * WAD_ONE).into(), 'no drift at all');
    }

    //
    // Case 14: a stored price outside the depth band is held, never reversed — the bounds always
    // contain the last stored price
    //

    // Below the floor (an agreed crash the Seer stored uncapped): no guarded update pushes
    // the price back up toward the stale floor, and a further fall under dissent is held
    #[test]
    fn test_excursion_below_floor_never_raised() {
        let (shrine, guard, host, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), 100);
        common::advance_intervals(1);
        let crashed: Wad = (10 * WAD_ONE).into();
        store(shrine, yang, crashed);
        common::advance_intervals(1);

        // a flat market: the ~19.8e18 floor over the stale memory raises it on neither path
        let bounded: Wad = host.bound(yang, crashed, BoundDirective::UpFrozen, YangAdapterClass::Independent);
        assert_eq!(bounded, crashed, "up-frozen price raised");
        let bounded: Wad = host.bound(yang, crashed, BoundDirective::Standard, YangAdapterClass::Independent);
        assert_eq!(bounded, crashed, "standard price raised");

        let mut spy = spy_events();
        let candidate: Wad = (9 * WAD_ONE).into();
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::Standard, YangAdapterClass::Independent);
        assert_eq!(bounded, crashed, "fall past floor not held");
        // memory = (94 x 100e18 + 10e18) / 95, floored
        let memory: Wad = (9410 * WAD_ONE / 95).into();
        spy
            .assert_emitted(
                @array![
                    candidate_bounded_event(
                        guard, yang, candidate, crashed, memory, Bound::LastPrice, ConsecutiveClamps::Down(1),
                    ),
                ],
            );
    }

    // Above the ceiling (an agreed pump): a further rise is held at the last price, while a
    // return toward the depth band follows the market within the speed band
    #[test]
    fn test_excursion_above_ceiling_held_not_reversed() {
        let (shrine, guard, host, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), 100);
        common::advance_intervals(1);
        let pumped: Wad = (300 * WAD_ONE).into();
        store(shrine, yang, pumped);
        common::advance_intervals(1);

        let mut spy = spy_events();
        let candidate: Wad = (310 * WAD_ONE).into();
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::Standard, YangAdapterClass::Independent);
        assert_eq!(bounded, pumped, "rise past ceiling not held");
        // memory = (94 x 100e18 + 300e18) / 95, floored
        let memory: Wad = (9700 * WAD_ONE / 95).into();
        spy
            .assert_emitted(
                @array![
                    candidate_bounded_event(
                        guard, yang, candidate, pumped, memory, Bound::LastPrice, ConsecutiveClamps::Up(1),
                    ),
                ],
            );

        let bounded: Wad = host
            .bound(yang, (250 * WAD_ONE).into(), BoundDirective::Standard, YangAdapterClass::Independent);
        assert_eq!(bounded, (250 * WAD_ONE).into(), "return move not followed");
        // a deeper fall is capped by the 25% step, not snapped to the ~138.9e18 ceiling
        let bounded: Wad = host
            .bound(yang, (100 * WAD_ONE).into(), BoundDirective::Standard, YangAdapterClass::Independent);
        assert_eq!(bounded, (225 * WAD_ONE).into(), "return move not rate capped");
    }

    // A confirmed collapse opens the floor, so it is stored far below the static floor; once it
    // is accepted the counters reset and the static floor (~19.7e18 over the 4-day memory) is
    // back above the price. The next accelerated update neither lifts the price to that floor
    // nor stops the fall for good: a further fall is held one interval (a consecutive clamp,
    // which re-opens the floor), then followed
    #[test]
    fn test_down_accelerated_collapse_not_reinflated() {
        let (shrine, guard, host, yang) = setup();
        seed_flat(shrine, yang, START_PRICE.into(), 200);

        let collapsed: Wad = WAD_ONE.into();
        let mut bounded: Wad = START_PRICE.into();
        for _ in 0..3_u8 {
            common::advance_intervals(1);
            bounded = host.bound(yang, collapsed, BoundDirective::DownAccelerated, YangAdapterClass::Native);
            store(shrine, yang, bounded);
        }
        assert_eq!(bounded, collapsed, "collapse not priced");

        common::advance_intervals(1);
        let bounded: Wad = host.bound(yang, collapsed, BoundDirective::DownAccelerated, YangAdapterClass::Native);
        assert_eq!(bounded, collapsed, "collapse re-inflated");
        assert_eq!(guard.get_consecutive_clamps(yang), ConsecutiveClamps::None, "flat market clamped");
        store(shrine, yang, bounded);

        common::advance_intervals(1);
        let mut spy = spy_events();
        let falling: Wad = (9 * WAD_ONE / 10).into();
        let bounded: Wad = host.bound(yang, falling, BoundDirective::DownAccelerated, YangAdapterClass::Native);
        assert_eq!(bounded, collapsed, "further fall not held");
        assert_eq!(guard.get_consecutive_clamps(yang), ConsecutiveClamps::DownAccelerated(1), "hold not counted");
        // memory = (187 x 100e18 + 75e18 + 37.5e18 + 1e18 + 1e18) / 191, floored
        let memory: Wad = (188145 * WAD_ONE / 10 / 191).into();
        spy
            .assert_emitted(
                @array![
                    candidate_bounded_event(
                        guard,
                        yang,
                        falling,
                        collapsed,
                        memory,
                        Bound::LastPrice,
                        ConsecutiveClamps::DownAccelerated(1),
                    ),
                ],
            );
        store(shrine, yang, bounded);

        common::advance_intervals(1);
        let bounded: Wad = host.bound(yang, falling, BoundDirective::DownAccelerated, YangAdapterClass::Native);
        assert_eq!(bounded, falling, "fall not followed after hold");
        assert_eq!(guard.get_consecutive_clamps(yang), ConsecutiveClamps::None, "clamps not reset");
    }

    // An edge exactly at the last stored price is the edge, not a hold: the floor
    // memory = (94 x 237e18 + 47e18) / 95 = 235e18 exactly, so the 80% floor sits at 47e18
    #[test]
    fn test_floor_at_last_price_is_edge_not_hold() {
        let (shrine, guard, host, yang) = setup();
        seed_flat(shrine, yang, (237 * WAD_ONE).into(), 100);
        common::advance_intervals(1);
        let last: Wad = (47 * WAD_ONE).into();
        store(shrine, yang, last);
        common::advance_intervals(1);

        let mut spy = spy_events();
        let candidate: Wad = (40 * WAD_ONE).into();
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::Standard, YangAdapterClass::Independent);
        assert_eq!(bounded, last, "wrong floor clamp");
        spy
            .assert_emitted(
                @array![
                    candidate_bounded_event(
                        guard,
                        yang,
                        candidate,
                        last,
                        (235 * WAD_ONE).into(),
                        Bound::DepthBandEdge,
                        ConsecutiveClamps::Down(1),
                    ),
                ],
            );
    }

    // The ceiling counterpart: memory = (94 x 2341e18 + 3196e18) / 95 = 2350e18 exactly, so
    // the 36% ceiling sits at 3196e18
    #[test]
    fn test_ceiling_at_last_price_is_edge_not_hold() {
        let (shrine, guard, host, yang) = setup();
        seed_flat(shrine, yang, (2341 * WAD_ONE).into(), 100);
        common::advance_intervals(1);
        let last: Wad = (3196 * WAD_ONE).into();
        store(shrine, yang, last);
        common::advance_intervals(1);

        let mut spy = spy_events();
        let candidate: Wad = (3300 * WAD_ONE).into();
        let bounded: Wad = host.bound(yang, candidate, BoundDirective::Standard, YangAdapterClass::Independent);
        assert_eq!(bounded, last, "wrong ceiling clamp");
        spy
            .assert_emitted(
                @array![
                    candidate_bounded_event(
                        guard,
                        yang,
                        candidate,
                        last,
                        (2350 * WAD_ONE).into(),
                        Bound::DepthBandEdge,
                        ConsecutiveClamps::Up(1),
                    ),
                ],
            );
    }

    //
    // Case 15: guard invariants under arbitrary excursions and candidates
    //

    // Property: whatever level the last stored price sits at relative to the memory (an
    // Exempt excursion from 1% to 4x of it), one guarded update never moves the price past
    // the candidate nor against it, never raises it under UpFrozen, and respects the
    // per-interval rate-of-change caps
    #[test]
    #[fuzzer(runs: 64, seed: 20261105)]
    fn test_bound_invariants(excursion_pct: u16, candidate_pct: u16, directive_choice: u8) {
        let (shrine, guard, host, yang) = setup();
        // the shortest memory window keeps each run cheap
        let params = GuardParams {
            minimum_depth_band_intervals: price_guard_component::MINIMUM_DEPTH_BAND_INTERVALS_LOWER_BOUND,
            ..seer_utils::std_independent_guard(),
        };
        guard.set_guard_params(YangAdapterClass::Independent, params);
        seed_flat(shrine, yang, START_PRICE.into(), params.minimum_depth_band_intervals + 2);

        let last_raw: u128 = START_PRICE * (excursion_pct % 400 + 1).into() / 100;
        let last: Wad = last_raw.into();
        let candidate: Wad = (last_raw * (candidate_pct % 1000 + 1).into() / 100).into();
        let directive: BoundDirective = match directive_choice % 3 {
            0 => BoundDirective::Standard,
            1 => BoundDirective::UpFrozen,
            _ => BoundDirective::DownAccelerated,
        };
        common::advance_intervals(1);
        store(shrine, yang, last);
        common::advance_intervals(1);

        let bounded: Wad = host.bound(yang, candidate, directive, YangAdapterClass::Independent);

        assert(min(last, candidate) <= bounded && bounded <= max(last, candidate), 'moved past or against');
        if directive == BoundDirective::UpFrozen {
            assert(bounded <= last, 'up-frozen price raised');
        }
        // one interval elapsed and the counters are fresh: the plain caps bound the move
        let up_capped: Wad = last + wadray::rmul_rw(params.up_speed_limit, last);
        let down_capped: Wad = last - wadray::rmul_rw(params.down_speed_limit, last);
        assert(down_capped <= bounded && bounded <= up_capped, 'rate-of-change cap exceeded');
    }

    //
    // Case 16: guard invariants over sequences of updates
    //

    fn pseudo_random(seed: felt252, index: u32) -> u128 {
        let hash: u256 = poseidon_hash_span(array![seed, index.into()].span()).into();
        hash.low
    }

    // Property: over a random sequence of guarded updates of a Native yang (any directive, candidates from 1% to
    // 4x of the last price, a TWAP candidate that has fallen, has not, or is saturated, and gaps of zero to five
    // intervals, zero being a repeat within the interval), every update
    // - stores a price between the last price and the candidate, never past the candidate nor against it;
    // - never raises the price under `UpFrozen`;
    // - holds the price and the streak when it repeats an interval without confirming;
    // - rises by at most the up speed limit per elapsed interval;
    // - falls by at most one down step while it is unconfirmed or its TWAP has not fallen;
    // - leaves no streak when the candidate is stored, and a streak of the move's direction when it is not
    #[test]
    #[fuzzer(runs: 24, seed: 20261215)]
    fn test_bound_sequence_invariants(seed: felt252) {
        let (shrine, guard, host, yang) = setup();
        let params: GuardParams = seer_utils::std_native_guard();
        seed_flat(shrine, yang, START_PRICE.into(), NATIVE_HISTORY);

        let mut index: u32 = 0;
        for _ in 0..12_u8 {
            let gap: u64 = match pseudo_random(seed, index) % 4 {
                0 => 0,
                1 => 1,
                2 => 2,
                _ => 5,
            };
            let directive: BoundDirective = match pseudo_random(seed, index + 1) % 3 {
                0 => BoundDirective::Standard,
                1 => BoundDirective::UpFrozen,
                _ => BoundDirective::DownAccelerated,
            };
            let candidate_pct: u128 = pseudo_random(seed, index + 2) % 400 + 1;
            let twap_choice: u128 = pseudo_random(seed, index + 3) % 3;
            index += 4;

            common::advance_intervals(gap);
            let (last, _, interval_last) = shrine.get_current_yang_price(yang);
            let interval_now: u64 = get_block_timestamp() / TIME_INTERVAL;
            let is_repeat: bool = interval_last == interval_now;
            let streak_before: ConsecutiveClamps = guard.get_consecutive_clamps(yang);

            let last_raw: u128 = last.into();
            let candidate: Wad = (last_raw / 100 * candidate_pct).into();
            let twap_is_saturated: bool = twap_choice == 2;
            let twap_candidate: Wad = match twap_choice {
                0 => candidate,
                1 => last,
                _ => Bounded::<u128>::MAX.into(),
            };

            let bounded: Wad = host
                .bound_with_twap(yang, candidate, twap_candidate, directive, YangAdapterClass::Native);
            let streak: ConsecutiveClamps = guard.get_consecutive_clamps(yang);

            assert(min(last, candidate) <= bounded && bounded <= max(last, candidate), 'moved past or against');
            if directive == BoundDirective::UpFrozen {
                assert(bounded <= last, 'up-frozen price raised');
            }

            if is_repeat {
                // only a confirmed update may replace a price in its interval, and only a frozen one
                if directive != BoundDirective::DownAccelerated {
                    assert_eq!(bounded, last, "repeat moved the price");
                    assert_eq!(streak, streak_before, "repeat moved the streak");
                }
            } else {
                let elapsed: u128 = min(interval_now - interval_last, price_guard_component::MAX_SPEED_BAND_INTERVALS)
                    .into();
                let max_pct_increase: Ray = params.up_speed_limit * (elapsed * RAY_ONE).into();
                assert(bounded <= last + wadray::rmul_rw(max_pct_increase, last), 'up speed limit exceeded');

                if directive != BoundDirective::DownAccelerated || twap_is_saturated {
                    assert(
                        bounded >= last - wadray::rmul_rw(params.down_speed_limit, last), 'down speed limit exceeded',
                    );
                }

                if bounded == candidate {
                    assert_eq!(streak, ConsecutiveClamps::None, "streak kept by a stored candidate");
                } else if candidate > last {
                    match streak {
                        ConsecutiveClamps::Up(_) => {},
                        _ => core::panic_with_felt252('rise clamped without Up streak'),
                    }
                } else {
                    match streak {
                        ConsecutiveClamps::Down(_) | ConsecutiveClamps::DownAccelerated(_) |
                        ConsecutiveClamps::DownAcceleratedPaused(_) => {},
                        _ => core::panic_with_felt252('fall clamped without its streak'),
                    }
                }
            }

            store(shrine, yang, bounded);
        }
    }
}
