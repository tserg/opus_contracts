mod test_seer {
    use access_control::{IAccessControlDispatcher, IAccessControlDispatcherTrait};
    use core::num::traits::Zero;
    use opus::core::roles::seer_roles;
    use opus::core::seer::seer as seer_contract;
    use opus::core::shrine::shrine::TIME_INTERVAL as SHRINE_INTERVAL;
    use opus::external::ekubo::ekubo::SPOT_TWAP_DURATION;
    use opus::external::ekubo::{IEkuboOracleDispatcher, IEkuboOracleDispatcherTrait, ekubo as ekubo_contract};
    use opus::external::independent_adapter::{IIndependentAdapterDispatcher, IIndependentAdapterDispatcherTrait};
    use opus::external::interfaces::{ITaskDispatcher, ITaskDispatcherTrait};
    use opus::external::native_adapter::{INativeAdapterDispatcher, INativeAdapterDispatcherTrait};
    use opus::interfaces::IERC20::{IERC20DispatcherTrait, IMintableDispatcher, IMintableDispatcherTrait};
    use opus::interfaces::ISeer::ISeerDispatcherTrait;
    use opus::interfaces::ISentinel::ISentinelDispatcherTrait;
    use opus::interfaces::IShrine::IShrineDispatcherTrait;
    use opus::mock::mock_ekubo_core::IMockEkuboCoreDispatcherTrait;
    use opus::mock::mock_ekubo_oracle_extension::IMockEkuboOracleExtensionDispatcherTrait;
    use opus::mock::mock_pragma::IMockPragmaDispatcherTrait;
    use opus::tests::common;
    use opus::tests::external::utils::{ekubo_utils, pragma_utils};
    use opus::tests::seer::utils::seer_utils;
    use opus::tests::seer::utils::seer_utils::SeerTestConfig;
    use opus::types::ekubo::PoolKey;
    use opus::types::pragma::PragmaPricesResponse;
    use opus::types::{
        AssetInfo, BoundDirective, ConsecutiveClamps, GuardParams, RawPrices, YangAdapterClass, YangSuspensionStatus,
    };
    use opus::utils::ekubo_oracle_adapter::ekubo_oracle_adapter_component;
    use opus::utils::price_guard::{IPriceGuardDispatcher, IPriceGuardDispatcherTrait, price_guard_component};
    use snforge_std::{
        CheatSpan, EventSpyAssertionsTrait, EventSpyTrait, cheat_caller_address, spy_events,
        start_cheat_block_timestamp_global, start_cheat_caller_address, stop_cheat_caller_address,
    };
    use starknet::{ContractAddress, get_block_timestamp};
    use wadray::{RAY_ONE, RAY_PERCENT, WAD_ONE, Wad};

    //
    // Helpers
    //

    // The Purger's entry point, called with the role the Purger holds
    fn update_prices(cfg: SeerTestConfig) {
        let purger: ContractAddress = 'purger'.try_into().unwrap();
        common::grant_role_for_address(cfg.seer.contract_address, seer_roles::PURGER, purger);
        cheat_caller_address(cfg.seer.contract_address, purger, CheatSpan::TargetCalls(1));
        cfg.seer.update_prices();
    }

    // Refreshes all Independent feeds at the current timestamp, advances one interval
    // and performs a first full price update, so every yang has a current baseline
    fn setup_synced() -> SeerTestConfig {
        let cfg = seer_utils::deploy_full();
        seer_utils::refresh_independent(cfg, cfg.eth, seer_utils::ETH_INIT_PRICE.into());
        seer_utils::refresh_independent(cfg, cfg.wbtc, seer_utils::WBTC_INIT_PRICE.into());
        common::advance_intervals(1);
        update_prices(cfg);
        cfg
    }

    fn current_price(cfg: SeerTestConfig, yang: ContractAddress) -> Wad {
        let (price, _, _) = cfg.shrine.get_current_yang_price(yang);
        price
    }

    // Stores `price` for `yang` in each of the next `intervals` intervals, so the guard's
    // memory is a true trailing average rather than the last price standing in for it
    fn seed_flat_history(cfg: SeerTestConfig, yang: ContractAddress, price: Wad, intervals: u64) {
        start_cheat_caller_address(cfg.shrine.contract_address, common::SHRINE_ADMIN);
        let mut seeded: u64 = 0;
        while seeded != intervals {
            common::advance_intervals(1);
            cfg.shrine.advance(yang, price);
            seeded += 1;
        }
        stop_cheat_caller_address(cfg.shrine.contract_address);
    }

    // Stores each of `yangs` at its current price in each of the next `intervals` intervals, so the
    // guard's memory is a true trailing average for all of them
    fn seed_flat_histories(cfg: SeerTestConfig, yangs: Span<ContractAddress>, intervals: u64) {
        let mut prices: Array<Wad> = Default::default();
        for yang in yangs {
            prices.append(current_price(cfg, *yang));
        }

        start_cheat_caller_address(cfg.shrine.contract_address, common::SHRINE_ADMIN);
        let mut seeded: u64 = 0;
        while seeded != intervals {
            common::advance_intervals(1);
            let mut yang_prices: Span<Wad> = prices.span();
            for yang in yangs {
                cfg.shrine.advance(*yang, *yang_prices.pop_front().unwrap());
            }
            seeded += 1;
        }
        stop_cheat_caller_address(cfg.shrine.contract_address);
    }

    fn price_update_event(
        cfg: SeerTestConfig,
        adapter: ContractAddress,
        yang: ContractAddress,
        price: Wad,
        candidate: Wad,
        directive: BoundDirective,
    ) -> (ContractAddress, seer_contract::Event) {
        (
            cfg.seer.contract_address,
            seer_contract::Event::PriceUpdate(
                seer_contract::PriceUpdate { adapter, yang, price, candidate, directive },
            ),
        )
    }

    fn price_update_missed_event(
        cfg: SeerTestConfig, yang: ContractAddress,
    ) -> (ContractAddress, seer_contract::Event) {
        (cfg.seer.contract_address, seer_contract::Event::PriceUpdateMissed(seer_contract::PriceUpdateMissed { yang }))
    }

    //
    // Setup & wiring
    //

    #[test]
    fn test_setup() {
        let cfg = seer_utils::deploy_full();
        let seer_ac = IAccessControlDispatcher { contract_address: cfg.seer.contract_address };
        assert_eq!(seer_ac.get_roles(common::SEER_ADMIN), seer_roles::ADMIN, "wrong role for admin");

        assert_eq!(
            cfg.seer.get_class_adapter(YangAdapterClass::Independent), cfg.independent, "wrong independent adapter",
        );
        assert_eq!(cfg.seer.get_class_adapter(YangAdapterClass::Native), cfg.native, "wrong native adapter");
        assert_eq!(cfg.seer.get_yang_adapter_class(cfg.eth), YangAdapterClass::Independent, "wrong eth class");
        assert_eq!(cfg.seer.get_yang_adapter_class(cfg.lords), YangAdapterClass::Native, "wrong lords class");

        let expected_cap: wadray::Ray = (25 * RAY_PERCENT).into();
        assert_eq!(
            cfg.guard.get_guard_params(YangAdapterClass::Independent).up_speed_limit,
            expected_cap,
            "wrong independent guard",
        );
        let expected_cap: wadray::Ray = (50 * RAY_PERCENT).into();
        assert_eq!(
            cfg.guard.get_guard_params(YangAdapterClass::Native).up_speed_limit, expected_cap, "wrong native guard",
        );
    }

    #[test]
    #[should_panic(expected: 'SEER: Invalid class')]
    fn test_get_class_adapter_invalid_class() {
        let cfg = seer_utils::deploy_full();
        cfg.seer.get_class_adapter(YangAdapterClass::None);
    }

    #[test]
    fn test_set_class_adapter() {
        let cfg = seer_utils::deploy_full();
        let mut spy = spy_events();

        // any non-zero address is accepted as the Independent adapter
        cheat_caller_address(cfg.seer.contract_address, common::SEER_ADMIN, CheatSpan::TargetCalls(1));
        cfg.seer.set_class_adapter(YangAdapterClass::Independent, common::NON_ZERO_ADDR);

        assert_eq!(cfg.seer.get_class_adapter(YangAdapterClass::Independent), common::NON_ZERO_ADDR, "adapter not set");
        assert_eq!(cfg.seer.get_class_adapter(YangAdapterClass::Native), cfg.native, "wrong slot written");
        spy
            .assert_emitted(
                @array![
                    (
                        cfg.seer.contract_address,
                        seer_contract::Event::ClassAdapterSet(
                            seer_contract::ClassAdapterSet {
                                class: YangAdapterClass::Independent, adapter: common::NON_ZERO_ADDR,
                            },
                        ),
                    ),
                ],
            );
    }

    // The class batches share the oracle token's median prices through the Ekubo oracle's cache, which each update
    // clears once its batches are done, so a later batch in the same block reads the extension
    #[test]
    fn test_update_prices_clears_cached_oracle_token_prices() {
        let cfg = setup_synced();
        let oracle_token: ContractAddress = ekubo_utils::oracle_token(cfg.mock_ext);
        // at most one quote token: the mock's 6-decimal oracle token ranks past the usable bound above it
        let half: Wad = (WAD_ONE / 2).into();
        ekubo_utils::set_uniform_wad_price(cfg.mock_ext, oracle_token, cfg.quote_tokens, half);

        let batch: Span<AssetInfo> = array![
            AssetInfo { address: oracle_token, decimals: ekubo_utils::ORACLE_TOKEN_DECIMALS },
        ]
            .span();
        let raw_prices: RawPrices = *IEkuboOracleDispatcher { contract_address: cfg.ekubo }
            .fetch_raw_prices(batch)
            .at(0);
        let expected = RawPrices { spot: half, twap: half };
        assert_eq!(raw_prices, expected, "cached prices outlived the update");
    }

    #[test]
    fn test_set_yang_adapter_class() {
        let cfg = seer_utils::deploy_full();
        let mut spy = spy_events();

        cheat_caller_address(cfg.seer.contract_address, common::SEER_ADMIN, CheatSpan::TargetCalls(1));
        cfg.seer.set_yang_adapter_class(cfg.eth, YangAdapterClass::Native);

        assert_eq!(cfg.seer.get_yang_adapter_class(cfg.eth), YangAdapterClass::Native, "class not set");
        spy
            .assert_emitted(
                @array![
                    (
                        cfg.seer.contract_address,
                        seer_contract::Event::YangAdapterClassSet(
                            seer_contract::YangAdapterClassSet { yang: cfg.eth, class: YangAdapterClass::Native },
                        ),
                    ),
                ],
            );
    }

    // Classing caches the yang's gate from the Sentinel, so a token the Sentinel does not hold
    // cannot be classed
    #[test]
    #[should_panic(expected: 'SEER: Yang not in Sentinel')]
    fn test_set_yang_adapter_class_not_in_sentinel_fail() {
        let cfg = seer_utils::deploy_full();
        let token: ContractAddress = common::deploy_token(
            'Token', 'TKN', 18, WAD_ONE.into(), common::ADMIN, Option::None,
        );

        cheat_caller_address(cfg.seer.contract_address, common::SEER_ADMIN, CheatSpan::TargetCalls(1));
        cfg.seer.set_yang_adapter_class(token, YangAdapterClass::Independent);
    }

    #[test]
    fn test_set_guard_params() {
        let cfg = seer_utils::deploy_full();
        let mut spy = spy_events();

        let params = GuardParams {
            depth_band_ceiling: (50 * RAY_PERCENT).into(),
            minimum_depth_band_intervals: 48,
            ..seer_utils::std_native_guard(),
        };
        cheat_caller_address(cfg.seer.contract_address, common::SEER_ADMIN, CheatSpan::TargetCalls(1));
        cfg.guard.set_guard_params(YangAdapterClass::Native, params);

        assert_eq!(cfg.guard.get_guard_params(YangAdapterClass::Native), params, "native params not set");
        assert_eq!(
            cfg.guard.get_guard_params(YangAdapterClass::Independent),
            seer_utils::std_independent_guard(),
            "wrong class written",
        );
        spy
            .assert_emitted(
                @array![
                    (
                        cfg.seer.contract_address,
                        seer_contract::Event::PriceGuardEvent(
                            price_guard_component::Event::GuardParamsUpdated(
                                price_guard_component::GuardParamsUpdated { class: YangAdapterClass::Native, params },
                            ),
                        ),
                    ),
                ],
            );
    }

    //
    // Class routing: a native yang can never be exempt, and each class clamps with
    // its own parameter set (independent x1.25 vs native x1.5 on the same shape)
    //

    #[test]
    fn test_class_routing_and_native_never_exempt() {
        let cfg = setup_synced();
        // a full native window of history for both yangs, so each class clamps against its own
        // trailing average
        let native_window: u64 = seer_utils::std_native_guard().minimum_depth_band_intervals;
        seed_flat_histories(cfg, array![cfg.eth, cfg.lords].span(), native_window);
        let eth_last: Wad = current_price(cfg, cfg.eth);
        let lords_last: Wad = current_price(cfg, cfg.lords);

        common::advance_intervals(1);

        // ETH: valid Pragma at 10x, Ekubo legs left at the old price -> sources disagree
        // -> Bound with the Pragma candidate, clamped by the INDEPENDENT set
        let eth_candidate: Wad = (eth_last.into() * 10_u128).into();
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, cfg.eth, eth_candidate, get_block_timestamp());

        // LORDS: both venues agree at 10x -> DownAccelerated (never Exempt), clamped by
        // the NATIVE set
        let lords_candidate: Wad = (lords_last.into() * 10_u128).into();
        seer_utils::set_lords_market(cfg, lords_candidate);

        let mut spy = spy_events();
        update_prices(cfg);

        let expected_eth: Wad = eth_last + wadray::rmul_rw((25 * RAY_PERCENT).into(), eth_last);
        // the 1.38x depth band ceiling over the flat native memory binds under the 50% rate-of-change step
        let expected_lords: Wad = lords_last + wadray::rmul_rw((38 * RAY_PERCENT).into(), lords_last);
        assert_eq!(current_price(cfg, cfg.eth), expected_eth, "wrong independent clamp");
        assert_eq!(current_price(cfg, cfg.lords), expected_lords, "wrong native clamp");
        spy
            .assert_emitted(
                @array![
                    price_update_event(
                        cfg, cfg.independent, cfg.eth, expected_eth, eth_candidate, BoundDirective::Standard,
                    ),
                    price_update_event(
                        cfg, cfg.native, cfg.lords, expected_lords, lords_candidate, BoundDirective::DownAccelerated,
                    ),
                ],
            );
    }

    //
    // Exempt path: agreeing independent sources skip the guard and reset the clamp counters
    //

    #[test]
    fn test_exempt_skips_guard_and_resets_clamp_counters() {
        let cfg = setup_synced();
        let eth_last: Wad = current_price(cfg, cfg.eth);

        // dissent up-clamp first: counters (1, 0)
        common::advance_intervals(1);
        let eth_candidate: Wad = (eth_last.into() * 10_u128).into();
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, cfg.eth, eth_candidate, get_block_timestamp());
        update_prices(cfg);
        assert_eq!(cfg.guard.get_consecutive_clamps(cfg.eth), ConsecutiveClamps::Up(1), "wrong counts after clamp");

        // agreement at 10x: stored uncapped and counters reset
        common::advance_intervals(1);
        seer_utils::refresh_independent(cfg, cfg.eth, eth_candidate);
        update_prices(cfg);

        assert_eq!(current_price(cfg, cfg.eth), eth_candidate, "exempt price was capped");
        assert_eq!(cfg.guard.get_consecutive_clamps(cfg.eth), ConsecutiveClamps::None, "clamp counters not reset");
    }

    //
    // Per-yang error isolation: one broken feed cannot block the others
    //

    #[test]
    fn test_per_yang_err_isolation() {
        let cfg = setup_synced();

        common::advance_intervals(1);
        let eth_price: Wad = (2000 * WAD_ONE).into();
        seer_utils::refresh_independent(cfg, cfg.eth, eth_price);

        // break WBTC: invalid Pragma (too few sources) and dead Ekubo legs
        let invalid_response = PragmaPricesResponse {
            price: pragma_utils::convert_price_to_pragma_scale(seer_utils::WBTC_INIT_PRICE.into()),
            decimals: opus::constants::PRAGMA_DECIMALS.into(),
            last_updated_timestamp: get_block_timestamp(),
            num_sources_aggregated: 1,
            expiration_timestamp: Option::None,
        };
        cfg.mock_pragma.next_get_data(opus::constants::WBTC_USD_PAIR_ID, invalid_response);
        seer_utils::set_ekubo_prices(cfg, cfg.wbtc, Zero::zero());

        let mut spy = spy_events();
        update_prices(cfg);

        spy
            .assert_emitted(
                @array![
                    price_update_missed_event(cfg, cfg.wbtc),
                    price_update_event(cfg, cfg.independent, cfg.eth, eth_price, eth_price, BoundDirective::Exempt),
                    (
                        cfg.seer.contract_address,
                        seer_contract::Event::UpdatePricesDone(seer_contract::UpdatePricesDone {}),
                    ),
                ],
            );
    }

    //
    // Same-interval repeats: guarded directives hold the stored price (interval
    // idempotence — no cap stacking), while the Exempt path re-advances so genuine
    // same-interval repricings (e.g. the Purger's post-redistribution rebase) land
    //

    #[test]
    fn test_same_interval_repeat_guarded_holds_exempt_reprices() {
        let cfg = setup_synced();
        let eth_stored: Wad = current_price(cfg, cfg.eth);

        // guarded repeat: valid Pragma at 10x with stale Ekubo legs -> Bound;
        // the guard holds the already-stored price for this interval
        let dissent_price: Wad = (eth_stored.into() * 10_u128).into();
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, cfg.eth, dissent_price, get_block_timestamp());
        update_prices(cfg);
        assert_eq!(current_price(cfg, cfg.eth), eth_stored, "guarded repeat moved price");
        assert_eq!(cfg.guard.get_consecutive_clamps(cfg.eth), ConsecutiveClamps::None, "repeat should not clamp");

        // exempt repeat: agreeing sources at a new price re-advance in the same interval
        let flip_price: Wad = (2500 * WAD_ONE).into();
        seer_utils::refresh_independent(cfg, cfg.eth, flip_price);
        let mut spy = spy_events();
        update_prices(cfg);
        assert_eq!(current_price(cfg, cfg.eth), flip_price, "exempt repeat missed");
        spy
            .assert_emitted(
                @array![
                    price_update_event(cfg, cfg.independent, cfg.eth, flip_price, flip_price, BoundDirective::Exempt),
                ],
            );
    }

    //
    // End-to-end two speeds for the Native class
    //

    #[test]
    fn test_two_speeds_confirmed_collapse() {
        let cfg = setup_synced();
        let lords_last: Wad = current_price(cfg, cfg.lords);
        let crash_price: Wad = WAD_ONE.into();

        // both venues agree at the crash price: the acceleration escalates per clamp
        seer_utils::set_lords_market(cfg, crash_price);

        // step 1: base step 25%
        common::advance_intervals(1);
        update_prices(cfg);
        let step1: Wad = lords_last - wadray::rmul_rw((25 * RAY_PERCENT).into(), lords_last);
        assert_eq!(current_price(cfg, cfg.lords), step1, "wrong confirmed step 1");

        // step 2: doubled step 50%
        common::advance_intervals(1);
        update_prices(cfg);
        let step2: Wad = step1 - wadray::rmul_rw((50 * RAY_PERCENT).into(), step1);
        assert_eq!(current_price(cfg, cfg.lords), step2, "wrong confirmed step 2");

        // step 3: fully open; the candidate itself is accepted (~90 min for -99%)
        common::advance_intervals(1);
        update_prices(cfg);
        common::assert_equalish(
            current_price(cfg, cfg.lords), crash_price, 1000000_u128.into(), 'wrong confirmed step 3',
        );
    }

    // A dip in the 60-second window alone, with the reference pool moved to agree around each read: the updates are
    // `DownAccelerated`, but the 6-hour window has not fallen, so the price walks at the base step where the
    // acceleration would have halved it at the second update and stored the dip whole at the third
    #[test]
    fn test_spot_dip_walks_without_twap() {
        let cfg = setup_synced();
        let task = ITaskDispatcher { contract_address: cfg.seer.contract_address };
        let dip: Wad = (30 * WAD_ONE).into();

        ekubo_utils::set_uniform_wad_price_for_period(
            cfg.mock_ext, cfg.lords, cfg.quote_tokens, dip, SPOT_TWAP_DURATION,
        );
        ekubo_utils::set_pair_wad_price_for_period(
            cfg.mock_ext, cfg.lords, *cfg.quote_tokens.at(0), SPOT_TWAP_DURATION, dip,
        );
        seer_utils::set_ref_pool_price(cfg, dip);

        let mut expected: Wad = current_price(cfg, cfg.lords);
        let mut clamps: u32 = 0;
        while clamps != 3 {
            common::advance_intervals(1);
            task.execute_task();
            expected = expected - wadray::rmul_rw((25 * RAY_PERCENT).into(), expected);
            clamps += 1;
            assert_eq!(current_price(cfg, cfg.lords), expected, "not a walking step");
            assert_eq!(
                cfg.guard.get_consecutive_clamps(cfg.lords),
                ConsecutiveClamps::DownAccelerated(clamps),
                "not confirmed",
            );
        }
    }

    // The Purger's update compares the TWAP at the asset amount of the last stored price, the scale of the history
    // the guard measures it against. After a rise of 20% in the amount, a 6-hour reading at 68% of the start price
    // is below the threshold at the old amount (about 75%) and above it at the new one (81.6%): the fall accelerates,
    // and the accelerated price carries the rebase
    #[test]
    fn test_update_prices_compares_twap_at_last_asset_amt() {
        let cfg = setup_synced();
        let task = ITaskDispatcher { contract_address: cfg.seer.contract_address };
        let start: Wad = current_price(cfg, cfg.lords);
        seed_flat_history(cfg, cfg.lords, start, 200);
        let dai: ContractAddress = *cfg.quote_tokens.at(0);
        let start_raw: u128 = start.into();

        // a dip of the 60-second window alone, confirmed by the reference pool: one walking step arms the streak
        let dip: Wad = (start_raw / 100).into();
        ekubo_utils::set_uniform_wad_price_for_period(
            cfg.mock_ext, cfg.lords, cfg.quote_tokens, dip, SPOT_TWAP_DURATION,
        );
        ekubo_utils::set_pair_wad_price_for_period(cfg.mock_ext, cfg.lords, dai, SPOT_TWAP_DURATION, dip);
        seer_utils::set_ref_pool_price(cfg, dip);
        common::advance_intervals(1);
        task.execute_task();
        assert_eq!(current_price(cfg, cfg.lords), (start_raw / 100 * 75).into(), "first step not a walk");

        let gate: ContractAddress = cfg.sentinel.get_gate_address(cfg.lords);
        IMintableDispatcher { contract_address: cfg.lords }.mint(gate, common::erc20(cfg.lords).balance_of(gate) / 5);
        ekubo_utils::set_uniform_wad_price_for_period(
            cfg.mock_ext, cfg.lords, cfg.quote_tokens, (start_raw / 100 * 68).into(), ekubo_utils::EKUBO_TWAP_DURATION,
        );
        common::advance_intervals(1);
        update_prices(cfg);

        // from 75% the doubled step stores 37.5%, and the rebase of 20% makes it 45%
        common::assert_equalish(
            current_price(cfg, cfg.lords),
            (start_raw / 100 * 45).into(),
            REBASE_ROUNDING_TOLERANCE.into(),
            'TWAP compared at the new amount',
        );
    }

    #[test]
    fn test_two_speeds_degraded_walk() {
        let cfg = setup_synced();
        let lords_last: Wad = current_price(cfg, cfg.lords);
        let crash_price: Wad = WAD_ONE.into();

        // extension prices crash but the reference pool disagrees: every update degrades,
        // and the downside stays at walking pace with no acceleration
        seer_utils::set_ekubo_prices(cfg, cfg.lords, crash_price);

        let mut expected: Wad = lords_last;
        let mut i: u8 = 0;
        while i != 3 {
            common::advance_intervals(1);
            update_prices(cfg);
            expected = expected - wadray::rmul_rw((25 * RAY_PERCENT).into(), expected);
            assert_eq!(current_price(cfg, cfg.lords), expected, "wrong degraded step");
            i += 1;
        }
    }

    // The sender of an update controls the reference pool check: at every interval's first update
    // the sender swaps the reference pool back to the pre-crash price around its own read, which
    // diverges, and a confirmed update follows in the same interval. Both go through the
    // permissionless `execute_task`, which takes no frequency check, so the collapse is priced at
    // the confirmed pace of `test_two_speeds_confirmed_collapse`
    #[test]
    fn test_confirmed_update_replaces_forced_divergence() {
        let cfg = setup_synced();
        let task = ITaskDispatcher { contract_address: cfg.seer.contract_address };
        let lords_last: Wad = current_price(cfg, cfg.lords);
        let crash_price: Wad = WAD_ONE.into();
        seer_utils::set_lords_market(cfg, crash_price);

        let step1: Wad = lords_last - wadray::rmul_rw((25 * RAY_PERCENT).into(), lords_last);
        let step2: Wad = step1 - wadray::rmul_rw((50 * RAY_PERCENT).into(), step1);
        for confirmed_price in array![step1, step2, crash_price].span() {
            common::advance_intervals(1);
            seer_utils::set_ref_pool_price(cfg, lords_last);
            task.execute_task();
            seer_utils::set_ref_pool_price(cfg, crash_price);

            task.execute_task();
            common::assert_equalish(
                current_price(cfg, cfg.lords), *confirmed_price, 1000000_u128.into(), 'not priced as confirmed',
            );
        }
    }

    //
    // Configuration gap: a `None`-classed yang emits YangNotConfigured
    //

    fn yang_not_configured_event(
        seer: ContractAddress, yang: ContractAddress,
    ) -> (ContractAddress, seer_contract::Event) {
        (seer, seer_contract::Event::YangNotConfigured(seer_contract::YangNotConfigured { yang }))
    }

    // De-listing a yang (class None) in a wired system: the yang emits YangNotConfigured
    // (not PriceUpdateMissed) while the others keep updating
    #[test]
    fn test_none_class_not_configured() {
        let cfg = setup_synced();

        cheat_caller_address(cfg.seer.contract_address, common::SEER_ADMIN, CheatSpan::TargetCalls(1));
        cfg.seer.set_yang_adapter_class(cfg.wbtc, YangAdapterClass::None);

        common::advance_intervals(1);
        let eth_price: Wad = seer_utils::ETH_INIT_PRICE.into();
        seer_utils::refresh_independent(cfg, cfg.eth, eth_price);
        let mut spy = spy_events();
        update_prices(cfg);

        spy
            .assert_emitted(
                @array![
                    yang_not_configured_event(cfg.seer.contract_address, cfg.wbtc),
                    price_update_event(cfg, cfg.independent, cfg.eth, eth_price, eth_price, BoundDirective::Exempt),
                ],
            );
        spy.assert_not_emitted(@array![price_update_missed_event(cfg, cfg.wbtc)]);
    }

    // A permanently suspended yang is skipped entirely — neither PriceUpdate nor
    // PriceUpdateMissed, and its stored price is untouched — while the others keep updating
    #[test]
    fn test_permanently_suspended_yang_skipped() {
        let cfg = setup_synced();

        cheat_caller_address(cfg.shrine.contract_address, common::SHRINE_ADMIN, CheatSpan::TargetCalls(1));
        cfg.shrine.suspend_yang(cfg.wbtc);

        // the suspension turns permanent after SUSPENSION_GRACE_PERIOD
        start_cheat_block_timestamp_global(
            get_block_timestamp() + opus::core::shrine::shrine::SUSPENSION_GRACE_PERIOD + 1,
        );
        assert_eq!(cfg.shrine.get_yang_suspension_status(cfg.wbtc), YangSuspensionStatus::Permanent, "wrong status");

        let eth_price: Wad = seer_utils::ETH_INIT_PRICE.into();
        seer_utils::refresh_independent(cfg, cfg.eth, eth_price);
        let mut spy = spy_events();
        update_prices(cfg);

        spy
            .assert_emitted(
                @array![
                    price_update_event(cfg, cfg.independent, cfg.eth, eth_price, eth_price, BoundDirective::Exempt),
                ],
            );
        spy.assert_not_emitted(@array![price_update_missed_event(cfg, cfg.wbtc)]);

        // no shrine slot is written for the suspended yang this interval (price reads are
        // zeroed for Permanent yangs, so the exact slot is the observable)
        let interval_now: u64 = get_block_timestamp() / SHRINE_INTERVAL;
        let (slot_price, _) = cfg.shrine.get_yang_price(cfg.wbtc, interval_now);
        assert(slot_price.is_zero(), 'suspended yang advanced');
        let (eth_slot, _) = cfg.shrine.get_yang_price(cfg.eth, interval_now);
        assert_eq!(eth_slot, eth_price, "active yang not advanced");
    }

    // The price stored for `yang` in the current interval's Shrine slot (zero if none was stored)
    fn current_slot_price(cfg: SeerTestConfig, yang: ContractAddress) -> Wad {
        let (slot_price, _) = cfg.shrine.get_yang_price(yang, get_block_timestamp() / SHRINE_INTERVAL);
        slot_price
    }

    fn update_at(cfg: SeerTestConfig, timestamp: u64) {
        start_cheat_block_timestamp_global(timestamp);
        seer_utils::refresh_independent(cfg, cfg.eth, seer_utils::ETH_INIT_PRICE.into());
        seer_utils::refresh_independent(cfg, cfg.wbtc, seer_utils::WBTC_INIT_PRICE.into());
        update_prices(cfg);
    }

    // The Seer re-reads a yang's suspension only once the grace period has passed since it read the
    // yang unsuspended. Suspended in the very block of that reading, the yang turns permanent
    // exactly at the deadline: it is priced one interval before and skipped at the deadline itself
    #[test]
    fn test_suspension_permanent_at_deadline_skips_yang() {
        let cfg = setup_synced();
        let deadline: u64 = get_block_timestamp() + opus::core::shrine::shrine::SUSPENSION_GRACE_PERIOD;

        cheat_caller_address(cfg.shrine.contract_address, common::SHRINE_ADMIN, CheatSpan::TargetCalls(1));
        cfg.shrine.suspend_yang(cfg.wbtc);

        update_at(cfg, deadline - SHRINE_INTERVAL);
        assert_eq!(cfg.shrine.get_yang_suspension_status(cfg.wbtc), YangSuspensionStatus::Temporary, "not temporary");
        let expected: Wad = seer_utils::WBTC_INIT_PRICE.into() * cfg.sentinel.get_asset_amt_per_yang(cfg.wbtc);
        assert_eq!(current_slot_price(cfg, cfg.wbtc), expected, "temporarily suspended yang not priced");

        let mut spy = spy_events();
        update_at(cfg, deadline);
        assert_eq!(cfg.shrine.get_yang_suspension_status(cfg.wbtc), YangSuspensionStatus::Permanent, "not permanent");
        assert(current_slot_price(cfg, cfg.wbtc).is_zero(), 'delisted yang advanced');
        spy.assert_not_emitted(@array![price_update_missed_event(cfg, cfg.wbtc)]);
    }

    // A suspension the Seer reads while it is temporary keeps the yang priced and is re-read at every
    // update, so the yang is skipped from the first update at which the suspension is permanent,
    // even though that comes a grace period after the Seer's last unsuspended reading
    #[test]
    fn test_temporary_suspension_rechecked_every_update() {
        let cfg = setup_synced();
        let deadline: u64 = get_block_timestamp() + opus::core::shrine::shrine::SUSPENSION_GRACE_PERIOD;

        let suspension_ts: u64 = get_block_timestamp() + SHRINE_INTERVAL;
        start_cheat_block_timestamp_global(suspension_ts);
        cheat_caller_address(cfg.shrine.contract_address, common::SHRINE_ADMIN, CheatSpan::TargetCalls(1));
        cfg.shrine.suspend_yang(cfg.wbtc);

        update_at(cfg, deadline);
        assert_eq!(cfg.shrine.get_yang_suspension_status(cfg.wbtc), YangSuspensionStatus::Temporary, "not temporary");
        assert(current_slot_price(cfg, cfg.wbtc).is_non_zero(), 'temporary suspension not priced');

        update_at(cfg, suspension_ts + opus::core::shrine::shrine::SUSPENSION_GRACE_PERIOD);
        assert_eq!(cfg.shrine.get_yang_suspension_status(cfg.wbtc), YangSuspensionStatus::Permanent, "not permanent");
        assert(current_slot_price(cfg, cfg.wbtc).is_zero(), 'delisted yang advanced');
    }

    //
    // Access control
    //

    // The keeper prices a subset of the yangs, and only the yangs it names are priced
    #[test]
    fn test_update_yang_prices_prices_named_yangs_only() {
        let cfg = setup_synced();
        let (_, _, wbtc_interval_before) = cfg.shrine.get_current_yang_price(cfg.wbtc);

        common::advance_intervals(1);
        let eth_price: Wad = (seer_utils::ETH_INIT_PRICE + WAD_ONE).into();
        seer_utils::refresh_independent(cfg, cfg.eth, eth_price);
        seer_utils::refresh_independent(cfg, cfg.wbtc, seer_utils::WBTC_INIT_PRICE.into());
        let not_a_yang: ContractAddress = 'not a yang'.try_into().unwrap();

        let keeper: ContractAddress = 'keeper'.try_into().unwrap();
        common::grant_role_for_address(cfg.seer.contract_address, seer_roles::KEEPER, keeper);

        let mut spy = spy_events();
        cheat_caller_address(cfg.seer.contract_address, keeper, CheatSpan::TargetCalls(1));
        cfg.seer.update_yang_prices(array![cfg.eth, not_a_yang].span());

        let (eth, _, eth_interval) = cfg.shrine.get_current_yang_price(cfg.eth);
        assert_eq!(eth, eth_price * cfg.sentinel.get_asset_amt_per_yang(cfg.eth), "named yang not priced");
        assert_eq!(eth_interval, get_block_timestamp() / SHRINE_INTERVAL, "named yang not priced now");
        let (_, _, wbtc_interval) = cfg.shrine.get_current_yang_price(cfg.wbtc);
        assert_eq!(wbtc_interval, wbtc_interval_before, "unnamed yang priced");
        spy.assert_emitted(@array![yang_not_configured_event(cfg.seer.contract_address, not_a_yang)]);
    }

    fn update_yang_prices(cfg: SeerTestConfig, yangs: Span<ContractAddress>) {
        let keeper: ContractAddress = 'keeper'.try_into().unwrap();
        common::grant_role_for_address(cfg.seer.contract_address, seer_roles::KEEPER, keeper);
        cheat_caller_address(cfg.seer.contract_address, keeper, CheatSpan::TargetCalls(1));
        cfg.seer.update_yang_prices(yangs);
    }

    // A subset update is an ordinary update: a rise of the gate's asset amount per yang stays inside the guarded
    // candidate, as in `execute_task`, where the Purger's `update_prices` in the same state carries it in full
    #[test]
    fn test_update_yang_prices_does_not_carry_rebase() {
        let cfg = setup_synced();
        let market: Wad = seer_utils::ETH_INIT_PRICE.into();

        let gate: ContractAddress = cfg.sentinel.get_gate_address(cfg.eth);
        IMintableDispatcher { contract_address: cfg.eth }.mint(gate, common::erc20(cfg.eth).balance_of(gate));

        // the venues disagree, so the directive is `Standard` and the guard binds
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, cfg.eth, market, get_block_timestamp());
        seer_utils::set_ekubo_prices(cfg, cfg.eth, market + wadray::rmul_rw((50 * RAY_PERCENT).into(), market));
        common::advance_intervals(1);
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, cfg.eth, market, get_block_timestamp());

        let last: Wad = current_price(cfg, cfg.eth);
        update_yang_prices(cfg, array![cfg.eth].span());

        let clamped: Wad = last + wadray::rmul_rw((25 * RAY_PERCENT).into(), last);
        assert_eq!(current_price(cfg, cfg.eth), clamped, "doubled amount per yang not clamped");
    }

    // A yang named twice is priced twice in the interval: the guard holds the first price, and the call completes
    #[test]
    fn test_update_yang_prices_repeated_yang_is_held() {
        let cfg = setup_synced();
        let last: Wad = current_price(cfg, cfg.lords);
        seed_flat_history(cfg, cfg.lords, last, 200);

        seer_utils::set_lords_market(cfg, (last.into() / 2_u128).into());
        common::advance_intervals(1);
        update_yang_prices(cfg, array![cfg.lords, cfg.lords].span());

        let clamped: Wad = last - wadray::rmul_rw((25 * RAY_PERCENT).into(), last);
        assert_eq!(current_price(cfg, cfg.lords), clamped, "second pricing in the interval moved the price");
        assert_eq!(
            cfg.guard.get_consecutive_clamps(cfg.lords), ConsecutiveClamps::DownAccelerated(1), "clamp counted twice",
        );
    }

    // An empty list prices nothing and completes
    #[test]
    fn test_update_yang_prices_empty_list() {
        let cfg = setup_synced();
        let (_, _, eth_interval_before) = cfg.shrine.get_current_yang_price(cfg.eth);

        common::advance_intervals(1);
        let mut spy = spy_events();
        update_yang_prices(cfg, array![].span());

        let (_, _, eth_interval) = cfg.shrine.get_current_yang_price(cfg.eth);
        assert_eq!(eth_interval, eth_interval_before, "yang priced");
        spy
            .assert_emitted(
                @array![
                    (
                        cfg.seer.contract_address,
                        seer_contract::Event::UpdatePricesDone(seer_contract::UpdatePricesDone {}),
                    ),
                ],
            );
    }

    #[test]
    #[should_panic(expected: 'Caller missing role')]
    fn test_update_yang_prices_unauthorized() {
        let cfg = seer_utils::deploy_full();

        cheat_caller_address(cfg.seer.contract_address, common::BAD_GUY, CheatSpan::TargetCalls(1));
        cfg.seer.update_yang_prices(array![cfg.eth].span());
    }

    #[test]
    #[should_panic(expected: 'Caller missing role')]
    fn test_update_yang_prices_admin_unauthorized() {
        let cfg = seer_utils::deploy_full();

        cheat_caller_address(cfg.seer.contract_address, common::SEER_ADMIN, CheatSpan::TargetCalls(1));
        cfg.seer.update_yang_prices(array![cfg.eth].span());
    }

    #[test]
    #[should_panic(expected: 'Caller missing role')]
    fn test_update_prices_unauthorized() {
        let cfg = seer_utils::deploy_full();
        cheat_caller_address(cfg.seer.contract_address, common::BAD_GUY, CheatSpan::TargetCalls(1));
        cfg.seer.update_prices();
    }

    // An update through `update_prices` is taken as the update after a redistribution, which only the Purger makes
    #[test]
    #[should_panic(expected: 'Caller missing role')]
    fn test_update_prices_admin_unauthorized() {
        let cfg = seer_utils::deploy_full();
        cheat_caller_address(cfg.seer.contract_address, common::SEER_ADMIN, CheatSpan::TargetCalls(1));
        cfg.seer.update_prices();
    }

    #[test]
    #[should_panic(expected: 'Caller missing role')]
    fn test_set_class_adapter_unauthorized() {
        let cfg = seer_utils::deploy_full();
        cheat_caller_address(cfg.seer.contract_address, common::BAD_GUY, CheatSpan::TargetCalls(1));
        cfg.seer.set_class_adapter(YangAdapterClass::Independent, cfg.independent);
    }

    #[test]
    #[should_panic(expected: 'Caller missing role')]
    fn test_set_yang_adapter_class_unauthorized() {
        let cfg = seer_utils::deploy_full();
        cheat_caller_address(cfg.seer.contract_address, common::BAD_GUY, CheatSpan::TargetCalls(1));
        cfg.seer.set_yang_adapter_class(cfg.eth, YangAdapterClass::None);
    }

    #[test]
    #[should_panic(expected: 'Caller missing role')]
    fn test_set_guard_params_unauthorized() {
        let cfg = seer_utils::deploy_full();
        cheat_caller_address(cfg.seer.contract_address, common::BAD_GUY, CheatSpan::TargetCalls(1));
        cfg.guard.set_guard_params(YangAdapterClass::Native, seer_utils::std_native_guard());
    }

    #[test]
    #[should_panic(expected: 'SEER: Invalid class')]
    fn test_set_class_adapter_invalid_class() {
        let cfg = seer_utils::deploy_full();
        cheat_caller_address(cfg.seer.contract_address, common::SEER_ADMIN, CheatSpan::TargetCalls(1));
        cfg.seer.set_class_adapter(YangAdapterClass::None, common::NON_ZERO_ADDR);
    }

    #[test]
    #[should_panic(expected: 'SEER: Zero address')]
    fn test_set_class_adapter_zero_fail() {
        let cfg = seer_utils::deploy_full();
        cheat_caller_address(cfg.seer.contract_address, common::SEER_ADMIN, CheatSpan::TargetCalls(1));
        cfg.seer.set_class_adapter(YangAdapterClass::Independent, Zero::zero());
    }

    // The Shrine has no `get_ekubo_oracle`, so it cannot be the Native adapter
    #[test]
    #[should_panic(expected: 'ENTRYPOINT_NOT_FOUND')]
    fn test_set_class_adapter_native_without_ekubo_oracle_fail() {
        let cfg = seer_utils::deploy_full();
        cheat_caller_address(cfg.seer.contract_address, common::SEER_ADMIN, CheatSpan::TargetCalls(1));
        cfg.seer.set_class_adapter(YangAdapterClass::Native, cfg.shrine.contract_address);
    }

    //
    // Memory continuity across a Seer redeploy and an adapter swap (design §6, §12):
    // the memory lives in Shrine, so it survives both — only the clamp counters reset
    //

    // Drives a Standard up-clamp on `yang` at the given market price (ekubo legs pulled
    // beyond epsilon so the Exempt path is out), leaving a clamp streak on the seer
    fn drive_standard_clamp(cfg: SeerTestConfig, yang: ContractAddress, market_price: Wad) {
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, yang, market_price, get_block_timestamp());
        // ekubo legs disagree with Pragma by well over epsilon
        seer_utils::set_ekubo_prices(
            cfg, yang, market_price - wadray::rmul_rw((50 * RAY_PERCENT).into(), market_price),
        );
        common::advance_intervals(1);
        update_prices(cfg);
    }

    #[test]
    fn test_memory_survives_seer_redeploy() {
        let cfg = setup_synced();

        let market: Wad = seer_utils::ETH_INIT_PRICE.into();
        let doubled: Wad = market * (2 * WAD_ONE).into();

        // a full memory window of flat history, so a true trailing average anchors the bound —
        // the property that must survive the redeploy
        seed_flat_history(cfg, cfg.eth, market, 96);

        // two clamps on the original deployment: streak (2, 0), stored at 1.25x then the
        // depth-band-raised second step
        drive_standard_clamp(cfg, cfg.eth, doubled);
        drive_standard_clamp(cfg, cfg.eth, doubled);
        assert_eq!(cfg.guard.get_consecutive_clamps(cfg.eth), ConsecutiveClamps::Up(2), "setup clamps");

        // redeploy the Seer against the same Shrine/Sentinel/adapters, which grant it their gated fetch
        let seer2 = seer_utils::deploy_seer(
            Option::None, cfg.shrine.contract_address, cfg.sentinel.contract_address, cfg.independent, cfg.native,
        );

        // pin counters are fresh on the new deployment, but the bound still anchors to the
        // pre-redeploy Shrine history: the clamp is the base 25% rate-of-change step
        let last: Wad = current_price(cfg, cfg.eth);
        let mut cfg2 = cfg;
        cfg2.seer = seer2;
        cfg2.guard = IPriceGuardDispatcher { contract_address: seer2.contract_address };

        // re-apply the per-yang configuration a real redeploy performs (§11): classes live in
        // the Seer's own storage and do not carry over
        cheat_caller_address(seer2.contract_address, common::SEER_ADMIN, CheatSpan::TargetCalls(3));
        seer2.set_yang_adapter_class(cfg.eth, YangAdapterClass::Independent);
        seer2.set_yang_adapter_class(cfg.wbtc, YangAdapterClass::Independent);
        seer2.set_yang_adapter_class(cfg.lords, YangAdapterClass::Native);

        pragma_utils::mock_valid_price_update(cfg2.mock_pragma, cfg.eth, doubled, get_block_timestamp());
        seer_utils::set_ekubo_prices(cfg2, cfg.eth, doubled - wadray::rmul_rw((50 * RAY_PERCENT).into(), doubled));
        common::advance_intervals(1);
        update_prices(cfg2);

        // fresh clamp counters on the redeployment...
        assert_eq!(
            cfg2.guard.get_consecutive_clamps(cfg.eth), ConsecutiveClamps::Up(1), "clamps not reset by redeploy",
        );
        // ...but the bound still anchors to the pre-redeploy Shrine memory: the ceiling
        // keeps the stored price above `last`, at the depth band edge — a lost memory
        // would hold the rise at `last` instead
        let stored: Wad = current_price(cfg, cfg.eth);
        let tolerance: Wad = wadray::rmul_rw((2 * RAY_PERCENT).into(), last);
        common::assert_equalish(stored, last, tolerance, 'memory not anchored to Shrine');
        assert(stored > last, 'memory lost: rise held');
    }

    #[test]
    fn test_memory_survives_adapter_swap() {
        let cfg = setup_synced();

        let market: Wad = seer_utils::ETH_INIT_PRICE.into();
        let doubled: Wad = market * (2 * WAD_ONE).into();
        drive_standard_clamp(cfg, cfg.eth, doubled);
        assert_eq!(cfg.guard.get_consecutive_clamps(cfg.eth), ConsecutiveClamps::Up(1), "setup clamp");

        // a second Independent stack with fresh mocks, swapped in as the class adapter
        let (independent2, mock_pragma2, mock_ext2, quote_tokens2) = seer_utils::deploy_independent_stack(
            array![cfg.eth].span(),
            array![market].span(),
            Option::None,
            Option::None,
            Option::None,
            Option::None,
            Option::None,
        );
        assert_eq!(quote_tokens2.len(), 3, "quote tokens");
        cheat_caller_address(cfg.seer.contract_address, common::SEER_ADMIN, CheatSpan::TargetCalls(1));
        cfg.seer.set_class_adapter(YangAdapterClass::Independent, independent2);
        common::grant_role_for_address(
            independent2, opus::external::roles::independent_adapter_roles::FETCH, cfg.seer.contract_address,
        );

        // drive the new stack into the same disagreeing + above-cap state
        pragma_utils::mock_valid_price_update(mock_pragma2, cfg.eth, doubled, get_block_timestamp());
        ekubo_utils::set_uniform_wad_price(
            mock_ext2, cfg.eth, quote_tokens2, doubled - wadray::rmul_rw((50 * RAY_PERCENT).into(), doubled),
        );
        common::advance_intervals(1);
        update_prices(cfg);

        assert_eq!(cfg.guard.get_consecutive_clamps(cfg.eth), ConsecutiveClamps::Up(2), "clamp streak not continuous");

        // the second consecutive up-clamp is depth-band-bound: the ceiling over the true
        // Shrine memory (~entry price, lagging the first clamp's 1.25x step) sits below
        // the 1.25x rate step — x1.36 over ~2002.5, 2723.407 measured, pinned at the
        // whole 2723 within half a wad unit. A swap that lost the memory would hold the
        // rise at `last` (2500) instead
        let expected: Wad = (2723 * WAD_ONE).into();
        let error_margin: Wad = (WAD_ONE / 2).into();
        let stored: Wad = current_price(cfg, cfg.eth);
        common::assert_equalish(stored, expected, error_margin, 'wrong depth-band-bound clamp');
    }

    // The Seer caches the Ekubo oracle address the Native adapter resolves, so a Native
    // adapter swap redirects the per-update cache clear to the new stack's oracle: the prices
    // the swap's first update caches never outlive it
    #[test]
    fn test_ekubo_oracle_follows_native_adapter_swap() {
        let cfg = setup_synced();

        // A second Native stack on its own Ekubo oracle, with the LORDS market and reference
        // pool re-created on its mocks
        let (independent2, _, mock_ext2, quote_tokens2) = seer_utils::deploy_independent_stack(
            array![].span(), array![].span(), Option::None, Option::None, Option::None, Option::None, Option::None,
        );
        let ekubo2: ContractAddress = IIndependentAdapterDispatcher { contract_address: independent2 }
            .get_ekubo_oracle();
        let (native2, mock_core2) = seer_utils::deploy_native_stack(ekubo2);
        common::grant_role_for_address(
            native2, opus::external::roles::native_adapter_roles::FETCH, cfg.seer.contract_address,
        );

        let market: Wad = seer_utils::LORDS_INIT_PRICE.into();
        ekubo_utils::set_uniform_wad_price(mock_ext2, cfg.lords, quote_tokens2, market);
        ekubo_utils::set_pair_wad_prices(mock_ext2, cfg.lords, quote_tokens2, market);

        let dai2: ContractAddress = *quote_tokens2.at(0);
        let (token0, token1) = seer_utils::sorted_pool_tokens(cfg.lords, dai2);
        let ref_pool2: PoolKey = PoolKey {
            token0,
            token1,
            fee: 0,
            tick_spacing: seer_utils::REF_POOL_TICK_SPACING,
            extension: seer_utils::REF_POOL_EXTENSION,
        };
        let ratio_x128: u256 = if ref_pool2.token0 == cfg.lords {
            seer_utils::wad_to_x128(market, 18, 18)
        } else {
            seer_utils::wad_to_x128(WAD_ONE.into() / market, 18, 18)
        };
        mock_core2.set_pool_liquidity(ref_pool2, seer_utils::REF_POOL_LIQUIDITY);
        mock_core2.set_pool_price(ref_pool2, seer_utils::sqrt_ratio_from_x128(ratio_x128));
        cheat_caller_address(native2, common::SEER_ADMIN, CheatSpan::TargetCalls(1));
        INativeAdapterDispatcher { contract_address: native2 }
            .set_reference_pool(cfg.lords, ref_pool2, seer_utils::REF_POOL_LIQUIDITY);

        cheat_caller_address(cfg.seer.contract_address, common::SEER_ADMIN, CheatSpan::TargetCalls(1));
        cfg.seer.set_class_adapter(YangAdapterClass::Native, native2);

        let mut spy = spy_events();
        common::advance_intervals(1);
        update_prices(cfg);

        // The update priced LORDS through the swapped-in stack
        let lords: felt252 = cfg.lords.into();
        let native2_felt: felt252 = native2.into();
        let events = spy.get_events();
        let mut priced_through_new_stack: bool = false;
        let mut i: u32 = 0;
        while i != events.events.len() {
            let (_, event) = events.events.at(i);
            if *event.keys[0] == selector!("PriceUpdate") && *event.keys[1] == lords && *event.data[0] == native2_felt {
                priced_through_new_stack = true;
            }
            i += 1;
        }
        assert(priced_through_new_stack, 'not priced via new stack');

        // A later batch in the same block must read the extension: the update's clear reached
        // the swapped-in stack's oracle
        let oracle_token2: ContractAddress = ekubo_utils::oracle_token(mock_ext2);
        let half: Wad = (WAD_ONE / 2).into();
        ekubo_utils::set_uniform_wad_price(mock_ext2, oracle_token2, quote_tokens2, half);
        let batch: Span<AssetInfo> = array![
            AssetInfo { address: oracle_token2, decimals: ekubo_utils::ORACLE_TOKEN_DECIMALS },
        ]
            .span();
        let raw_prices: RawPrices = *IEkuboOracleDispatcher { contract_address: ekubo2 }.fetch_raw_prices(batch).at(0);
        let expected = RawPrices { spot: half, twap: half };
        assert_eq!(raw_prices, expected, "cached prices outlived the update");
    }

    //
    // The gate's asset amount per yang: a rise in the keeper's update (a donation to the gate)
    // stays inside the guarded candidate — clamped when large (§2.3, §12) — while in
    // `update_prices`, which the Purger calls right after a redistribution, the rise is the
    // rebase and reaches the stored price in full under every directive
    //

    #[test]
    fn test_gate_donation_passes_through_guard() {
        let cfg = setup_synced();

        let market: Wad = seer_utils::ETH_INIT_PRICE.into();
        let ratio_before: Wad = cfg.sentinel.get_asset_amt_per_yang(cfg.eth);

        // a donation: assets flow into the gate without yang minted, doubling the asset amount
        // per yang
        let gate_address: ContractAddress = cfg.sentinel.get_gate_address(cfg.eth);
        IMintableDispatcher { contract_address: cfg.eth }
            .mint(gate_address, common::erc20(cfg.eth).balance_of(gate_address));
        let ratio_after: Wad = cfg.sentinel.get_asset_amt_per_yang(cfg.eth);
        assert_eq!(ratio_after, ratio_before * (2 * WAD_ONE).into(), "donation did not double ratio");

        // feeds unchanged at `market`; disagree them so the guard binds: the candidate is
        // market x ratio (x2), the stored price only the 25% rate step above the last
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, cfg.eth, market, get_block_timestamp());
        seer_utils::set_ekubo_prices(cfg, cfg.eth, market - wadray::rmul_rw((50 * RAY_PERCENT).into(), market));
        common::advance_intervals(1);

        let last: Wad = current_price(cfg, cfg.eth);
        let mut spy = spy_events();
        ITaskDispatcher { contract_address: cfg.seer.contract_address }.execute_task();

        let expected_candidate: Wad = market * ratio_after;
        let expected_stored: Wad = last + wadray::rmul_rw((25 * RAY_PERCENT).into(), last);
        assert_eq!(current_price(cfg, cfg.eth), expected_stored, "donation not clamped");
        spy
            .assert_emitted(
                @array![
                    price_update_event(
                        cfg, cfg.independent, cfg.eth, expected_stored, expected_candidate, BoundDirective::Standard,
                    ),
                ],
            );
    }

    fn unusable_oracle_token_price(
        cfg: SeerTestConfig, quote_token: ContractAddress, duration: u64, price_x128: u256,
    ) -> (ContractAddress, ekubo_contract::Event) {
        (
            cfg.ekubo,
            ekubo_contract::Event::EkuboOracleAdapterEvent(
                ekubo_oracle_adapter_component::Event::UnusableOracleTokenPrice(
                    ekubo_oracle_adapter_component::UnusableOracleTokenPrice { quote_token, duration, price_x128 },
                ),
            ),
        )
    }

    fn unusable_quote_leg(
        cfg: SeerTestConfig, caller: ContractAddress, base: ContractAddress, price_x128: u256,
    ) -> (ContractAddress, ekubo_contract::Event) {
        let quote: ContractAddress = ekubo_utils::oracle_token(cfg.mock_ext);
        (
            cfg.ekubo,
            ekubo_contract::Event::EkuboOracleAdapterEvent(
                ekubo_oracle_adapter_component::Event::UnusableQuoteLeg(
                    ekubo_oracle_adapter_component::UnusableQuoteLeg {
                        caller, base, quote, duration: SPOT_TWAP_DURATION, price_x128,
                    },
                ),
            ),
        )
    }

    // A quote leg parked past every bound — an empty pool moved to an extreme tick — is outvoted
    // by the median as a zero leg is, and the update completes for every yang, where the unchecked
    // conversion aborted it. The leg is reported at each window
    #[test]
    fn test_update_outvotes_quote_leg_past_usable_magnitude() {
        let cfg = setup_synced();
        let oracle_token: ContractAddress = ekubo_utils::oracle_token(cfg.mock_ext);
        let usdc: ContractAddress = *cfg.quote_tokens.at(1);

        common::advance_intervals(1);
        seer_utils::refresh_independent(cfg, cfg.eth, seer_utils::ETH_INIT_PRICE.into());
        seer_utils::refresh_independent(cfg, cfg.wbtc, seer_utils::WBTC_INIT_PRICE.into());
        let extreme: u256 = 340282367_u256 * ekubo_utils::TWO_POW_128;
        cfg.mock_ext.next_get_price_x128_over_last_for_period(oracle_token, usdc, SPOT_TWAP_DURATION, extreme);
        cfg
            .mock_ext
            .next_get_price_x128_over_last_for_period(oracle_token, usdc, seer_utils::EKUBO_TWAP_DURATION, extreme);

        let mut spy = spy_events();
        ITaskDispatcher { contract_address: cfg.seer.contract_address }.execute_task();

        assert_eq!(current_price(cfg, cfg.eth), seer_utils::ETH_INIT_PRICE.into(), "eth price moved");
        assert_eq!(current_price(cfg, cfg.wbtc), seer_utils::WBTC_INIT_PRICE.into(), "wbtc price moved");
        assert_eq!(current_price(cfg, cfg.lords), seer_utils::LORDS_INIT_PRICE.into(), "lords price moved");
        spy
            .assert_emitted(
                @array![
                    unusable_oracle_token_price(cfg, usdc, SPOT_TWAP_DURATION, extreme),
                    unusable_oracle_token_price(cfg, usdc, seer_utils::EKUBO_TWAP_DURATION, extreme),
                ],
            );

        // the Purger's entry point completes too
        update_prices(cfg);
    }

    // An asset leg is priced with the decimals of the class adapter that fetches it, so a report of
    // an unusable asset leg in an update names that adapter as its caller
    #[test]
    fn test_update_reports_asset_legs_under_their_class_adapter() {
        let cfg = setup_synced();
        let oracle_token: ContractAddress = ekubo_utils::oracle_token(cfg.mock_ext);

        common::advance_intervals(1);
        seer_utils::refresh_independent(cfg, cfg.eth, seer_utils::ETH_INIT_PRICE.into());
        seer_utils::refresh_independent(cfg, cfg.wbtc, seer_utils::WBTC_INIT_PRICE.into());
        let high: u256 = 1000000000000000000000000_u256 * ekubo_utils::TWO_POW_128;
        cfg.mock_ext.next_get_price_x128_over_last_for_period(cfg.eth, oracle_token, SPOT_TWAP_DURATION, high);
        cfg.mock_ext.next_get_price_x128_over_last_for_period(cfg.lords, oracle_token, SPOT_TWAP_DURATION, high);

        let mut spy = spy_events();
        ITaskDispatcher { contract_address: cfg.seer.contract_address }.execute_task();

        spy
            .assert_emitted(
                @array![
                    unusable_quote_leg(cfg, cfg.independent, cfg.eth, high),
                    unusable_quote_leg(cfg, cfg.native, cfg.lords, high),
                ],
            );
    }

    const REDISTRIBUTED_TROVE_YANG_AMT: u128 = 10 * WAD_ONE;
    const RECIPIENT_TROVE_YANG_AMT: u128 = 30 * WAD_ONE;
    const SECOND_RECIPIENT_TROVE_YANG_AMT: u128 = 20 * WAD_ONE;
    const REDISTRIBUTED_TROVE_DEBT: u128 = 100 * WAD_ONE;

    // The guard and the Seer scale by a rebase in separate steps, and each step rounds down
    const REBASE_ROUNDING_TOLERANCE: u128 = 100; // wei of price

    // Trove 1 and trove 2 hold an 18-decimal `yang` whose gate converts one yang to one asset,
    // with the assets behind them in the gate, and trove 1 borrows
    fn open_troves(cfg: SeerTestConfig, yang: ContractAddress) {
        let gate: ContractAddress = cfg.sentinel.get_gate_address(yang);
        IMintableDispatcher { contract_address: yang }
            .mint(gate, (REDISTRIBUTED_TROVE_YANG_AMT + RECIPIENT_TROVE_YANG_AMT).into());

        start_cheat_caller_address(cfg.shrine.contract_address, common::SHRINE_ADMIN);
        cfg.shrine.deposit(yang, common::TROVE_1, REDISTRIBUTED_TROVE_YANG_AMT.into());
        cfg.shrine.deposit(yang, common::TROVE_2, RECIPIENT_TROVE_YANG_AMT.into());
        cfg.shrine.forge(common::TROVE1_OWNER_ADDR, common::TROVE_1, REDISTRIBUTED_TROVE_DEBT.into(), Zero::zero());
        stop_cheat_caller_address(cfg.shrine.contract_address);
    }

    // Trove 3 holds `yang` too, so that trove 2 can be redistributed after trove 1
    fn open_trove_3(cfg: SeerTestConfig, yang: ContractAddress) {
        let gate: ContractAddress = cfg.sentinel.get_gate_address(yang);
        IMintableDispatcher { contract_address: yang }.mint(gate, SECOND_RECIPIENT_TROVE_YANG_AMT.into());

        cheat_caller_address(cfg.shrine.contract_address, common::SHRINE_ADMIN, CheatSpan::TargetCalls(1));
        cfg.shrine.deposit(yang, common::TROVE_3, SECOND_RECIPIENT_TROVE_YANG_AMT.into());
    }

    // The Shrine redistributes a trove with all of its debt, as the Purger has it do when the
    // Absorber cannot cover an absorption: the trove's yang leaves the Shrine's total while its
    // assets stay in the gate, so the gate converts each remaining yang to more assets
    fn redistribute_trove(cfg: SeerTestConfig, trove_id: u64, trove_owner: ContractAddress) {
        start_cheat_caller_address(cfg.shrine.contract_address, common::SHRINE_ADMIN);
        cfg.shrine.melt(trove_owner, trove_id, Zero::zero());
        let debt: Wad = cfg.shrine.get_trove_health(trove_id).debt;
        cfg.shrine.redistribute(trove_id, debt, RAY_ONE.into());
        stop_cheat_caller_address(cfg.shrine.contract_address);
    }

    fn redistribute_trove_1(cfg: SeerTestConfig) {
        redistribute_trove(cfg, common::TROVE_1, common::TROVE1_OWNER_ADDR);
    }

    // A guarded price is already stored for the interval of the redistribution, as it is whenever
    // the keeper has updated before the Purger does: the guard holds that price, and the rebase
    // scales it
    #[test]
    fn test_redistribution_rebase_scales_held_price() {
        let cfg = setup_synced();
        open_troves(cfg, cfg.eth);

        let market: Wad = seer_utils::ETH_INIT_PRICE.into();
        let last: Wad = current_price(cfg, cfg.eth);
        let asset_amt_per_yang_before: Wad = cfg.sentinel.get_asset_amt_per_yang(cfg.eth);

        redistribute_trove_1(cfg);
        let asset_amt_per_yang_after: Wad = cfg.sentinel.get_asset_amt_per_yang(cfg.eth);
        assert(asset_amt_per_yang_after > asset_amt_per_yang_before, 'no rebase');

        // Ekubo dissents from Pragma, so the directive is Standard
        seer_utils::set_ekubo_prices(cfg, cfg.eth, market - wadray::rmul_rw((50 * RAY_PERCENT).into(), market));
        let mut spy = spy_events();
        update_prices(cfg);

        let expected_price: Wad = last * asset_amt_per_yang_after / asset_amt_per_yang_before;
        assert_eq!(current_price(cfg, cfg.eth), expected_price, "rebase not priced in full");
        assert_eq!(cfg.guard.get_consecutive_clamps(cfg.eth), ConsecutiveClamps::None, "held price clamped");
        spy
            .assert_emitted(
                @array![
                    price_update_event(
                        cfg,
                        cfg.independent,
                        cfg.eth,
                        expected_price,
                        market * asset_amt_per_yang_after,
                        BoundDirective::Standard,
                    ),
                ],
            );
    }

    // The guard clamps the asset's price in the first update of an interval, and the rebase scales
    // the clamped price: a fall that the reference pool disputes walks at the base step under
    // `UpFrozen`, the directive that holds a rebase back for as long as it lasts
    #[test]
    fn test_redistribution_rebase_scales_clamped_price() {
        let cfg = setup_synced();
        open_troves(cfg, cfg.lords);

        let crash_price: Wad = WAD_ONE.into();
        seer_utils::set_ekubo_prices(cfg, cfg.lords, crash_price);
        let last: Wad = current_price(cfg, cfg.lords);
        let asset_amt_per_yang_before: Wad = cfg.sentinel.get_asset_amt_per_yang(cfg.lords);

        common::advance_intervals(1);
        redistribute_trove_1(cfg);
        let asset_amt_per_yang_after: Wad = cfg.sentinel.get_asset_amt_per_yang(cfg.lords);
        assert(asset_amt_per_yang_after > asset_amt_per_yang_before, 'no rebase');

        let mut spy = spy_events();
        update_prices(cfg);

        let bounded: Wad = last - wadray::rmul_rw((25 * RAY_PERCENT).into(), last);
        let expected_price: Wad = bounded * asset_amt_per_yang_after / asset_amt_per_yang_before;
        assert_eq!(current_price(cfg, cfg.lords), expected_price, "rebase not priced in full");
        assert_eq!(cfg.guard.get_consecutive_clamps(cfg.lords), ConsecutiveClamps::Down(1), "wrong streak");
        spy
            .assert_emitted(
                @array![
                    price_update_event(
                        cfg,
                        cfg.native,
                        cfg.lords,
                        expected_price,
                        crash_price * asset_amt_per_yang_after,
                        BoundDirective::UpFrozen,
                    ),
                ],
            );
    }

    // A confirmed update replaces a frozen price that carries a rebase, and the price stored in its
    // place carries the rebase too. The extension's prices rise while the reference pool stays
    // behind, so the Purger's update after the redistribution is frozen at the last price, scaled
    // by the rebase. The reference pool then agrees, and the keeper's update is bounded at the
    // depth band's ceiling over the flat history, scaled by the same rebase
    #[test]
    fn test_redistribution_rebase_survives_replacement() {
        let cfg = setup_synced();
        open_troves(cfg, cfg.lords);
        let last: Wad = seer_utils::LORDS_INIT_PRICE.into();
        seed_flat_history(cfg, cfg.lords, last, 200);
        let asset_amt_per_yang_before: Wad = cfg.sentinel.get_asset_amt_per_yang(cfg.lords);

        let market: Wad = last + wadray::rmul_rw((50 * RAY_PERCENT).into(), last);
        seer_utils::set_ekubo_prices(cfg, cfg.lords, market);
        common::advance_intervals(1);
        redistribute_trove_1(cfg);
        let asset_amt_per_yang_after: Wad = cfg.sentinel.get_asset_amt_per_yang(cfg.lords);
        update_prices(cfg);

        seer_utils::set_ref_pool_price(cfg, market);
        ITaskDispatcher { contract_address: cfg.seer.contract_address }.execute_task();

        let confirmed: Wad = last + wadray::rmul_rw(seer_utils::std_native_guard().depth_band_ceiling, last);
        let expected_price: Wad = confirmed * asset_amt_per_yang_after / asset_amt_per_yang_before;
        common::assert_equalish(
            current_price(cfg, cfg.lords), expected_price, REBASE_ROUNDING_TOLERANCE.into(), 'rebase not kept',
        );
    }

    // The same with the market inside the band: the keeper's candidate carries the rebase already,
    // so the candidate is stored as it is and the rebase counts once
    #[test]
    fn test_redistribution_rebase_counts_once_in_accepted_replacement() {
        let cfg = setup_synced();
        open_troves(cfg, cfg.lords);
        let last: Wad = seer_utils::LORDS_INIT_PRICE.into();
        seed_flat_history(cfg, cfg.lords, last, 200);

        let market: Wad = last + wadray::rmul_rw((10 * RAY_PERCENT).into(), last);
        seer_utils::set_ekubo_prices(cfg, cfg.lords, market);
        common::advance_intervals(1);
        redistribute_trove_1(cfg);
        let asset_amt_per_yang_after: Wad = cfg.sentinel.get_asset_amt_per_yang(cfg.lords);
        update_prices(cfg);

        seer_utils::set_ref_pool_price(cfg, market);
        ITaskDispatcher { contract_address: cfg.seer.contract_address }.execute_task();

        let expected_price: Wad = market * asset_amt_per_yang_after;
        common::assert_equalish(
            current_price(cfg, cfg.lords), expected_price, REBASE_ROUNDING_TOLERANCE.into(), 'wrong replacement price',
        );
        assert_eq!(cfg.guard.get_consecutive_clamps(cfg.lords), ConsecutiveClamps::None, "candidate clamped");
    }

    // The same in a fall, with the keeper's update first. In the second interval of a confirmed
    // collapse the keeper's read of the reference pool diverges, so the price walks at the base
    // step, and the Purger's updates after two redistributions scale that held price. The keeper's
    // next read agrees, and its update stores the accelerated step in that price's place, scaled by
    // both rebases
    #[test]
    fn test_redistribution_rebases_survive_replacement_of_held_price() {
        let cfg = setup_synced();
        open_troves(cfg, cfg.lords);
        open_trove_3(cfg, cfg.lords);
        let task = ITaskDispatcher { contract_address: cfg.seer.contract_address };
        let asset_amt_per_yang_before: Wad = cfg.sentinel.get_asset_amt_per_yang(cfg.lords);

        let crash_price: Wad = WAD_ONE.into();
        seer_utils::set_lords_market(cfg, crash_price);
        common::advance_intervals(1);
        task.execute_task();
        let last: Wad = current_price(cfg, cfg.lords);

        common::advance_intervals(1);
        seer_utils::set_ref_pool_price(cfg, seer_utils::LORDS_INIT_PRICE.into());
        task.execute_task();
        redistribute_trove_1(cfg);
        update_prices(cfg);
        redistribute_trove(cfg, common::TROVE_2, common::TROVE2_OWNER_ADDR);
        update_prices(cfg);
        let asset_amt_per_yang_after: Wad = cfg.sentinel.get_asset_amt_per_yang(cfg.lords);

        seer_utils::set_ref_pool_price(cfg, crash_price);
        task.execute_task();

        let confirmed: Wad = last - wadray::rmul_rw((50 * RAY_PERCENT).into(), last);
        let expected_price: Wad = confirmed * asset_amt_per_yang_after / asset_amt_per_yang_before;
        common::assert_equalish(
            current_price(cfg, cfg.lords), expected_price, REBASE_ROUNDING_TOLERANCE.into(), 'rebases not kept',
        );
    }

    // Two redistributions in one interval: the Purger's update after the first is frozen, and its
    // update after the second is confirmed and replaces it. The price carries both rebases: the
    // guard scales its result by the first, which the frozen price carried, and the Seer scales it
    // by the second
    #[test]
    fn test_redistribution_rebase_survives_replacement_by_purger() {
        let cfg = setup_synced();
        open_troves(cfg, cfg.lords);
        open_trove_3(cfg, cfg.lords);
        let last: Wad = seer_utils::LORDS_INIT_PRICE.into();
        seed_flat_history(cfg, cfg.lords, last, 200);
        let asset_amt_per_yang_before: Wad = cfg.sentinel.get_asset_amt_per_yang(cfg.lords);

        let market: Wad = last + wadray::rmul_rw((50 * RAY_PERCENT).into(), last);
        seer_utils::set_ekubo_prices(cfg, cfg.lords, market);
        common::advance_intervals(1);
        redistribute_trove_1(cfg);
        update_prices(cfg);

        redistribute_trove(cfg, common::TROVE_2, common::TROVE2_OWNER_ADDR);
        let asset_amt_per_yang_after: Wad = cfg.sentinel.get_asset_amt_per_yang(cfg.lords);
        seer_utils::set_ref_pool_price(cfg, market);
        update_prices(cfg);

        let confirmed: Wad = last + wadray::rmul_rw(seer_utils::std_native_guard().depth_band_ceiling, last);
        let expected_price: Wad = confirmed * asset_amt_per_yang_after / asset_amt_per_yang_before;
        common::assert_equalish(
            current_price(cfg, cfg.lords), expected_price, REBASE_ROUNDING_TOLERANCE.into(), 'rebases not kept',
        );
    }

    // The Seer has no asset amount per yang to compare with at a yang's first price, so that price
    // is an ordinary guarded move in `update_prices` too: the reference pool disputes the
    // extension's prices, so the upside is frozen at the start price although the candidate
    // carries a rebase
    #[test]
    fn test_first_price_after_redistribution_is_not_rebased() {
        let cfg = seer_utils::deploy_full();
        open_troves(cfg, cfg.lords);
        redistribute_trove_1(cfg);
        assert_eq!(cfg.shrine.get_redistributions_count(), 1, "no redistribution");

        let start_price: Wad = seer_utils::LORDS_INIT_PRICE.into();
        seer_utils::set_ref_pool_price(cfg, (seer_utils::LORDS_INIT_PRICE / 2).into());
        seer_utils::refresh_independent(cfg, cfg.eth, seer_utils::ETH_INIT_PRICE.into());
        seer_utils::refresh_independent(cfg, cfg.wbtc, seer_utils::WBTC_INIT_PRICE.into());
        let mut spy = spy_events();
        update_prices(cfg);

        assert_eq!(current_price(cfg, cfg.lords), start_price, "first price rebased");
        spy
            .assert_emitted(
                @array![
                    price_update_event(
                        cfg,
                        cfg.native,
                        cfg.lords,
                        start_price,
                        start_price * cfg.sentinel.get_asset_amt_per_yang(cfg.lords),
                        BoundDirective::UpFrozen,
                    ),
                ],
            );
    }

    // Classing a yang again drops the amount of its last stored price, which brings the Seer
    // back in step after a price that it did not store: the next price is an ordinary guarded
    // move, and with the upside frozen the rebase of a redistribution since then does not lift it
    #[test]
    fn test_reclassing_drops_last_asset_amt_per_yang() {
        let cfg = setup_synced();
        open_troves(cfg, cfg.lords);
        let last: Wad = current_price(cfg, cfg.lords);

        common::advance_intervals(1);
        redistribute_trove_1(cfg);
        cheat_caller_address(cfg.seer.contract_address, common::SEER_ADMIN, CheatSpan::TargetCalls(1));
        cfg.seer.set_yang_adapter_class(cfg.lords, YangAdapterClass::Native);

        seer_utils::set_ref_pool_price(cfg, (seer_utils::LORDS_INIT_PRICE / 2).into());
        update_prices(cfg);

        assert_eq!(current_price(cfg, cfg.lords), last, "price rebased after reclassing");
    }

    // A donation to a gate that holds only the Sentinel's deposit makes one ETH yang convert to
    // 500,000,000.333333333 assets: the guarded price times that amount passes the Wad ceiling, and the
    // amount is not a whole number of Wad. The Purger's update scales the guard's result in 256 bits with
    // one rounding, so it neither overflows nor shaves a wei off the price it holds
    #[test]
    fn test_update_prices_scales_large_asset_amt_per_yang_exactly() {
        let cfg = setup_synced();
        let market: Wad = seer_utils::ETH_INIT_PRICE.into();

        let gate: ContractAddress = cfg.sentinel.get_gate_address(cfg.eth);
        assert_eq!(common::erc20(cfg.eth).balance_of(gate), 1000000000, "not only the Sentinel's deposit");
        IMintableDispatcher { contract_address: cfg.eth }.mint(gate, 499999999333333333);
        let asset_amt_per_yang: Wad = cfg.sentinel.get_asset_amt_per_yang(cfg.eth);
        assert_eq!(asset_amt_per_yang, 500000000333333333000000000_u128.into(), "wrong asset amount per yang");

        // The sources agree in a fresh interval, so the price is stored whole, at the new amount
        common::advance_intervals(1);
        seer_utils::refresh_independent(cfg, cfg.eth, market);
        ITaskDispatcher { contract_address: cfg.seer.contract_address }.execute_task();
        let stored: Wad = current_price(cfg, cfg.eth);
        assert_eq!(stored, market * asset_amt_per_yang, "not stored whole");

        // Ekubo dissents, so each Purger's update is guarded: the first holds the price for its interval,
        // and the next interval's bounds the same candidate to the same price
        seer_utils::set_ekubo_prices(cfg, cfg.eth, market - wadray::rmul_rw((50 * RAY_PERCENT).into(), market));
        update_prices(cfg);
        assert_eq!(current_price(cfg, cfg.eth), stored, "held price moved");

        common::advance_intervals(1);
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, cfg.eth, market, get_block_timestamp());
        update_prices(cfg);
        assert_eq!(current_price(cfg, cfg.eth), stored, "next interval's price moved");
    }

    // Half a LORDS token donated to a gate that holds only the Sentinel's deposit makes one yang convert to
    // 500,000,000 assets, and a price held just under `MAX_USABLE_PRICE` in both Ekubo windows times that
    // amount passes the Wad ceiling. LORDS misses the update and keeps its price, and the update goes ahead
    // for the other yangs. Before the check, the product aborted the update for every yang
    #[test]
    fn test_candidate_past_wad_ceiling_misses_update() {
        let cfg = setup_synced();
        let lords_price: Wad = current_price(cfg, cfg.lords);

        let gate: ContractAddress = cfg.sentinel.get_gate_address(cfg.lords);
        assert_eq!(common::erc20(cfg.lords).balance_of(gate), 1000000000, "not only the Sentinel's deposit");
        IMintableDispatcher { contract_address: cfg.lords }.mint(gate, 499999999000000000);
        assert_eq!(
            cfg.sentinel.get_asset_amt_per_yang(cfg.lords), (500000000 * WAD_ONE).into(), "wrong asset amount per yang",
        );

        common::advance_intervals(1);
        let eth_price: Wad = seer_utils::ETH_INIT_PRICE.into();
        seer_utils::refresh_independent(cfg, cfg.eth, eth_price);
        seer_utils::set_lords_market(cfg, (900000000000 * WAD_ONE).into());

        let mut spy = spy_events();
        ITaskDispatcher { contract_address: cfg.seer.contract_address }.execute_task();

        spy
            .assert_emitted(
                @array![
                    price_update_missed_event(cfg, cfg.lords),
                    price_update_event(cfg, cfg.independent, cfg.eth, eth_price, eth_price, BoundDirective::Exempt),
                    (
                        cfg.seer.contract_address,
                        seer_contract::Event::UpdatePricesDone(seer_contract::UpdatePricesDone {}),
                    ),
                ],
            );
        assert_eq!(current_price(cfg, cfg.lords), lords_price, "missed yang's price moved");
    }

    // The Seer scales a candidate by the gate's asset ratio exactly as the Gate computes it: with
    // more yang against the same assets, the ratio of the 8-decimal WBTC is an inexact quotient,
    // and the stored price is the market price times the Sentinel's ratio to the wei
    #[test]
    fn test_candidate_scales_by_gate_ratio_exactly() {
        let cfg = setup_synced();

        start_cheat_caller_address(cfg.shrine.contract_address, common::SHRINE_ADMIN);
        cfg.shrine.deposit(cfg.wbtc, common::TROVE_1, 123456789012345_u128.into());
        stop_cheat_caller_address(cfg.shrine.contract_address);
        let ratio: Wad = cfg.sentinel.get_asset_amt_per_yang(cfg.wbtc);
        assert_ne!(ratio, WAD_ONE.into(), "ratio unchanged");

        common::advance_intervals(1);
        let market: Wad = seer_utils::WBTC_INIT_PRICE.into();
        seer_utils::refresh_independent(cfg, cfg.eth, seer_utils::ETH_INIT_PRICE.into());
        seer_utils::refresh_independent(cfg, cfg.wbtc, market);
        update_prices(cfg);

        assert_eq!(current_price(cfg, cfg.wbtc), market * ratio, "price not scaled by the gate ratio");
    }

    //
    // Per-yang guard state: yangs clamped in opposite directions in the same update each keep
    // their own streak and take their step off their own last price (§12)
    //

    #[test]
    fn test_guard_state_isolated_per_yang() {
        let cfg = setup_synced();
        let eth_last: Wad = current_price(cfg, cfg.eth);
        let wbtc_last: Wad = current_price(cfg, cfg.wbtc);

        // WBTC's Pragma price quarters away from its Ekubo price while ETH's doubles away from its
        // own, so the same update clamps ETH up and WBTC down
        let wbtc_quartered: Wad = (seer_utils::WBTC_INIT_PRICE / 4).into();
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, cfg.wbtc, wbtc_quartered, get_block_timestamp());
        drive_standard_clamp(cfg, cfg.eth, (2 * seer_utils::ETH_INIT_PRICE).into());

        assert_eq!(cfg.guard.get_consecutive_clamps(cfg.eth), ConsecutiveClamps::Up(1), "eth streak");
        let expected_eth: Wad = eth_last + wadray::rmul_rw((25 * RAY_PERCENT).into(), eth_last);
        assert_eq!(current_price(cfg, cfg.eth), expected_eth, "eth cross-triggered");

        assert_eq!(cfg.guard.get_consecutive_clamps(cfg.wbtc), ConsecutiveClamps::Down(1), "wbtc streak");
        let expected_wbtc: Wad = wbtc_last - wadray::rmul_rw((25 * RAY_PERCENT).into(), wbtc_last);
        assert_eq!(current_price(cfg, cfg.wbtc), expected_wbtc, "wbtc cross-triggered");
    }

    // Depeg exploit regression: an agreed crash is stored uncapped (Exempt), leaving the
    // price far below the two-day memory. The next update, with the Ekubo leg lagging beyond
    // epsilon (Standard), must not pull the price back up to the stale depth band floor, which
    // would value the collateral at ~2x the market both sources report
    #[test]
    fn test_agreed_crash_not_reinflated_by_dissent() {
        let cfg = setup_synced();
        seed_flat_history(cfg, cfg.eth, seer_utils::ETH_INIT_PRICE.into(), 96);

        let crashed: Wad = (seer_utils::ETH_INIT_PRICE / 10).into();
        common::advance_intervals(1);
        seer_utils::refresh_independent(cfg, cfg.eth, crashed);
        update_prices(cfg);
        assert_eq!(current_price(cfg, cfg.eth), crashed, "agreed crash not stored");

        common::advance_intervals(1);
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, cfg.eth, crashed, get_block_timestamp());
        seer_utils::set_ekubo_prices(cfg, cfg.eth, crashed + wadray::rmul_rw((10 * RAY_PERCENT).into(), crashed));
        let mut spy = spy_events();
        update_prices(cfg);

        assert_eq!(current_price(cfg, cfg.eth), crashed, "dissent re-inflated the price");
        spy
            .assert_emitted(
                @array![price_update_event(cfg, cfg.independent, cfg.eth, crashed, crashed, BoundDirective::Standard)],
            );
    }
}
