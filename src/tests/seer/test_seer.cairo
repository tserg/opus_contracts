mod test_seer {
    use access_control::{IAccessControlDispatcher, IAccessControlDispatcherTrait};
    use core::num::traits::Zero;
    use opus::core::roles::seer_roles;
    use opus::core::seer::seer as seer_contract;
    use opus::external::independent_oracle::{IIndependentOracleDispatcher, IIndependentOracleDispatcherTrait};
    use opus::external::interfaces::{ITaskDispatcher, ITaskDispatcherTrait};
    use opus::interfaces::IOracle::{IOracleDispatcher, IOracleDispatcherTrait};
    use opus::interfaces::ISeer::ISeerDispatcherTrait;
    use opus::interfaces::IShrine::IShrineDispatcherTrait;
    use opus::mock::erc4626_mintable::{IMockERC4626Dispatcher, IMockERC4626DispatcherTrait};
    use opus::mock::mock_pragma::IMockPragmaDispatcherTrait;
    use opus::tests::common;
    use opus::tests::external::utils::pragma_utils;
    use opus::tests::seer::utils::seer_utils;
    use opus::tests::seer::utils::seer_utils::SeerTestConfig;
    use opus::tests::sentinel::utils::sentinel_utils;
    use opus::types::pragma::PragmaPricesResponse;
    use opus::types::{BoundDirective, PriceType, YangOracleClass};
    use snforge_std::{
        CheatSpan, EventSpyAssertionsTrait, cheat_caller_address, spy_events, start_cheat_block_timestamp_global,
    };
    use starknet::{ContractAddress, get_block_timestamp};
    use wadray::{RAY_PERCENT, WAD_ONE, Wad};

    //
    // Helpers
    //

    fn update_prices(cfg: SeerTestConfig) {
        cheat_caller_address(cfg.seer.contract_address, common::SEER_ADMIN, CheatSpan::TargetCalls(1));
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

    fn price_update_event(
        cfg: SeerTestConfig,
        oracle: ContractAddress,
        yang: ContractAddress,
        price: Wad,
        candidate: Wad,
        directive: BoundDirective,
    ) -> (ContractAddress, seer_contract::Event) {
        (
            cfg.seer.contract_address,
            seer_contract::Event::PriceUpdate(seer_contract::PriceUpdate { oracle, yang, price, candidate, directive }),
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
        assert(seer_ac.get_roles(common::SEER_ADMIN) == seer_roles::ADMIN, 'wrong role for admin');

        assert(
            cfg.seer.get_class_adapter(YangOracleClass::Independent) == cfg.independent, 'wrong independent adapter',
        );
        assert(cfg.seer.get_class_adapter(YangOracleClass::Native) == cfg.native, 'wrong native adapter');
        assert(cfg.seer.get_yang_oracle_class(cfg.eth) == YangOracleClass::Independent, 'wrong eth class');
        assert(cfg.seer.get_yang_oracle_class(cfg.lords) == YangOracleClass::Native, 'wrong lords class');

        let expected_cap: wadray::Ray = (25 * RAY_PERCENT).into();
        assert(
            cfg.seer.get_guard_params(YangOracleClass::Independent).up_rate_of_change_cap == expected_cap,
            'wrong independent guard',
        );
        let expected_cap: wadray::Ray = (50 * RAY_PERCENT).into();
        assert(
            cfg.seer.get_guard_params(YangOracleClass::Native).up_rate_of_change_cap == expected_cap,
            'wrong native guard',
        );
        assert(cfg.seer.get_update_frequency() == seer_utils::UPDATE_FREQUENCY, 'wrong frequency');
    }

    //
    // Update frequency bounds
    //

    #[test]
    fn test_set_update_frequency() {
        let cfg = seer_utils::deploy_full();
        let mut spy = spy_events();

        let new_frequency: u64 = 1200;
        cheat_caller_address(cfg.seer.contract_address, common::SEER_ADMIN, CheatSpan::TargetCalls(1));
        cfg.seer.set_update_frequency(new_frequency);
        assert(cfg.seer.get_update_frequency() == new_frequency, 'wrong update frequency');

        spy
            .assert_emitted(
                @array![
                    (
                        cfg.seer.contract_address,
                        seer_contract::Event::UpdateFrequencyUpdated(
                            seer_contract::UpdateFrequencyUpdated {
                                old_frequency: seer_utils::UPDATE_FREQUENCY, new_frequency,
                            },
                        ),
                    ),
                ],
            );
    }

    #[test]
    #[should_panic(expected: 'Caller missing role')]
    fn test_set_update_frequency_unauthorized() {
        let cfg = seer_utils::deploy_full();

        cheat_caller_address(cfg.seer.contract_address, common::BAD_GUY, CheatSpan::TargetCalls(1));
        cfg.seer.set_update_frequency(1200);
    }

    #[test]
    #[should_panic(expected: 'SEER: Frequency out of bounds')]
    fn test_set_update_frequency_oob_lower() {
        let cfg = seer_utils::deploy_full();

        let new_frequency: u64 = seer_contract::UPDATE_FREQUENCY_LOWER_BOUND - 1;
        cheat_caller_address(cfg.seer.contract_address, common::SEER_ADMIN, CheatSpan::TargetCalls(1));
        cfg.seer.set_update_frequency(new_frequency);
    }

    #[test]
    #[should_panic(expected: 'SEER: Frequency out of bounds')]
    fn test_set_update_frequency_oob_higher() {
        let cfg = seer_utils::deploy_full();

        let new_frequency: u64 = seer_contract::UPDATE_FREQUENCY_UPPER_BOUND + 1;
        cheat_caller_address(cfg.seer.contract_address, common::SEER_ADMIN, CheatSpan::TargetCalls(1));
        cfg.seer.set_update_frequency(new_frequency);
    }

    //
    // Class routing: a native yang can never be exempt, and each class clamps with
    // its own parameter set (independent x1.25 vs native x1.5 on the same shape)
    //

    #[test]
    fn test_class_routing_and_native_never_exempt() {
        let cfg = setup_synced();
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
        // the candidate the Native adapter sees is the ekubo min-of-medians, which carries
        // sub-wei truncation from the x128 round trip on 6-decimal quote legs — read it
        // from the same source instead of assuming the exact mock input
        let ekubo: ContractAddress = IIndependentOracleDispatcher { contract_address: cfg.independent }
            .get_ekubo_oracle();
        let lords_fetched: Wad = IOracleDispatcher { contract_address: ekubo }.fetch_price(cfg.lords).unwrap();

        let mut spy = spy_events();
        update_prices(cfg);

        let expected_eth: Wad = eth_last + wadray::rmul_rw((25 * RAY_PERCENT).into(), eth_last);
        let expected_lords: Wad = lords_last + wadray::rmul_rw((50 * RAY_PERCENT).into(), lords_last);
        assert(current_price(cfg, cfg.eth) == expected_eth, 'wrong independent clamp');
        assert(current_price(cfg, cfg.lords) == expected_lords, 'wrong native clamp');
        spy
            .assert_emitted(
                @array![
                    price_update_event(
                        cfg, cfg.independent, cfg.eth, expected_eth, eth_candidate, BoundDirective::Standard,
                    ),
                    price_update_event(
                        cfg, cfg.native, cfg.lords, expected_lords, lords_fetched, BoundDirective::DownAccelerated,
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
        assert(cfg.seer.get_consecutive_clamps(cfg.eth) == (1, 0), 'wrong counts after clamp');

        // agreement at 10x: stored uncapped and counters reset
        common::advance_intervals(1);
        seer_utils::refresh_independent(cfg, cfg.eth, eth_candidate);
        update_prices(cfg);

        assert(current_price(cfg, cfg.eth) == eth_candidate, 'exempt price was capped');
        assert(cfg.seer.get_consecutive_clamps(cfg.eth) == (0, 0), 'clamp counters not reset');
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
        let zero_prices: Span<u256> = array![0_u256, 0_u256, 0_u256].span();
        opus::mock::mock_ekubo_oracle_extension::set_next_ekubo_prices(
            cfg.mock_ext, cfg.wbtc, cfg.quote_tokens, zero_prices,
        );

        let mut spy = spy_events();
        update_prices(cfg);

        spy
            .assert_emitted(
                @array![
                    price_update_missed_event(cfg, cfg.wbtc),
                    price_update_event(cfg, cfg.independent, cfg.eth, eth_price, eth_price, BoundDirective::Exempt),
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
        assert(current_price(cfg, cfg.eth) == eth_stored, 'guarded repeat moved price');
        assert(cfg.seer.get_consecutive_clamps(cfg.eth) == (0, 0), 'repeat should not clamp');

        // exempt repeat: agreeing sources at a new price re-advance in the same interval
        let flip_price: Wad = (2500 * WAD_ONE).into();
        seer_utils::refresh_independent(cfg, cfg.eth, flip_price);
        let mut spy = spy_events();
        update_prices(cfg);
        assert(current_price(cfg, cfg.eth) == flip_price, 'exempt repeat missed');
        spy
            .assert_emitted(
                @array![
                    price_update_event(cfg, cfg.independent, cfg.eth, flip_price, flip_price, BoundDirective::Exempt),
                ],
            );
    }

    //
    // Vault scaling: value checks instead of a naked unwrap
    //

    #[test]
    fn test_vault_scaling() {
        let cfg = seer_utils::deploy_full();
        let (vaults, _) = sentinel_utils::add_vaults_to_sentinel(
            cfg.shrine, cfg.sentinel, cfg.classes.gate.expect('gate class'), Option::None, cfg.eth, cfg.wbtc,
        );
        let eth_vault: ContractAddress = *vaults.at(0);

        cheat_caller_address(cfg.seer.contract_address, common::SEER_ADMIN, CheatSpan::TargetCalls(2));
        cfg.seer.set_yang_oracle_class(eth_vault, YangOracleClass::Independent);
        cfg.seer.set_yang_price_type(eth_vault, PriceType::Vault);

        let eth_price: Wad = seer_utils::ETH_INIT_PRICE.into();
        let vault = IMockERC4626Dispatcher { contract_address: eth_vault };

        // zero conversion rate -> missed, other yangs unaffected
        seer_utils::refresh_independent(cfg, cfg.eth, eth_price);
        common::advance_intervals(1);
        vault.set_convert_to_assets_per_wad_scale(0);
        let mut spy = spy_events();
        update_prices(cfg);
        spy
            .assert_emitted(
                @array![
                    price_update_missed_event(cfg, eth_vault),
                    price_update_event(cfg, cfg.independent, cfg.eth, eth_price, eth_price, BoundDirective::Exempt),
                ],
            );

        // overflow-bound conversion rate -> missed
        common::advance_intervals(1);
        seer_utils::refresh_independent(cfg, cfg.eth, eth_price);
        vault.set_convert_to_assets_per_wad_scale(0x100000000000000000000000000000000_u256); // 2^128
        let mut spy = spy_events();
        update_prices(cfg);
        spy.assert_emitted(@array![price_update_missed_event(cfg, eth_vault)]);

        // sane rate: price = asset price x conversion rate x asset amount per yang (1)
        common::advance_intervals(1);
        seer_utils::refresh_independent(cfg, cfg.eth, eth_price);
        vault.set_convert_to_assets_per_wad_scale((2 * WAD_ONE).into());
        update_prices(cfg);
        let expected: Wad = eth_price * (2 * WAD_ONE).into();
        assert(current_price(cfg, eth_vault) == expected, 'wrong vault price');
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
        assert(current_price(cfg, cfg.lords) == step1, 'wrong confirmed step 1');

        // step 2: doubled step 50%
        common::advance_intervals(1);
        update_prices(cfg);
        let step2: Wad = step1 - wadray::rmul_rw((50 * RAY_PERCENT).into(), step1);
        assert(current_price(cfg, cfg.lords) == step2, 'wrong confirmed step 2');

        // step 3: fully open; the candidate itself is accepted (~90 min for -99%)
        common::advance_intervals(1);
        update_prices(cfg);
        common::assert_equalish(
            current_price(cfg, cfg.lords), crash_price, 1000000_u128.into(), 'wrong confirmed step 3',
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
            assert(current_price(cfg, cfg.lords) == expected, 'wrong degraded step');
            i += 1;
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
        cfg.seer.set_yang_oracle_class(cfg.wbtc, YangOracleClass::None);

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


    //
    // Task / frequency behavior
    //

    #[test]
    fn test_probe_task() {
        let cfg = setup_synced();
        let task = ITaskDispatcher { contract_address: cfg.seer.contract_address };

        assert(!task.probe_task(), 'should not be ready 1');

        start_cheat_block_timestamp_global(get_block_timestamp() + cfg.seer.get_update_frequency() - 1);
        assert(!task.probe_task(), 'should not be ready 2');

        start_cheat_block_timestamp_global(get_block_timestamp() + 1);
        assert(task.probe_task(), 'should be ready');
        task.execute_task();
        assert(!task.probe_task(), 'should not be ready 3');
    }

    #[test]
    #[should_panic(expected: 'SEER: Too soon to update prices')]
    fn test_execute_task_too_soon() {
        let cfg = setup_synced();
        let task = ITaskDispatcher { contract_address: cfg.seer.contract_address };
        task.execute_task();
    }

    //
    // Access control
    //

    #[test]
    #[should_panic(expected: 'Caller missing role')]
    fn test_update_prices_unauthorized() {
        let cfg = seer_utils::deploy_full();
        cheat_caller_address(cfg.seer.contract_address, common::BAD_GUY, CheatSpan::TargetCalls(1));
        cfg.seer.update_prices();
    }

    #[test]
    #[should_panic(expected: 'Caller missing role')]
    fn test_set_guard_params_unauthorized() {
        let cfg = seer_utils::deploy_full();
        cheat_caller_address(cfg.seer.contract_address, common::BAD_GUY, CheatSpan::TargetCalls(1));
        cfg.seer.set_guard_params(YangOracleClass::Native, seer_utils::std_native_guard());
    }

    #[test]
    #[should_panic(expected: 'SEER: Invalid class')]
    fn test_set_class_adapter_invalid_class() {
        let cfg = seer_utils::deploy_full();
        cheat_caller_address(cfg.seer.contract_address, common::SEER_ADMIN, CheatSpan::TargetCalls(1));
        cfg.seer.set_class_adapter(YangOracleClass::None, common::NON_ZERO_ADDR);
    }

    #[test]
    #[should_panic(expected: 'SEER: Zero address')]
    fn test_set_class_adapter_zero_fail() {
        let cfg = seer_utils::deploy_full();
        cheat_caller_address(cfg.seer.contract_address, common::SEER_ADMIN, CheatSpan::TargetCalls(1));
        cfg.seer.set_class_adapter(YangOracleClass::Independent, Zero::zero());
    }
}
