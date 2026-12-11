mod test_independent_adapter {
    use access_control::{IAccessControlDispatcher, IAccessControlDispatcherTrait};
    use core::num::traits::{Bounded, Zero};
    use opus::constants::{ETH_USD_PAIR_ID, PRAGMA_DECIMALS, WBTC_USD_PAIR_ID, XSTRK_USD_PAIR_ID};
    use opus::external::ekubo::ekubo::SPOT_TWAP_DURATION;
    use opus::external::independent_adapter::{
        IIndependentAdapterDispatcher, IIndependentAdapterDispatcherTrait, independent_adapter as independent_contract,
    };
    use opus::external::roles::independent_adapter_roles;
    use opus::interfaces::IClassAdapter::{IClassAdapterDispatcher, IClassAdapterDispatcherTrait};
    use opus::mock::mock_pragma::IMockPragmaDispatcherTrait;
    use opus::tests::common;
    use opus::tests::external::utils::independent_utils::IndependentTestConfig;
    use opus::tests::external::utils::{ekubo_utils, independent_utils, pragma_utils};
    use opus::types::BoundDirective;
    use opus::types::pragma::{AggregationMode, PairSettings, PragmaPricesResponse, PriceValidityThresholds};
    use snforge_std::trace::{CallTrace, get_call_trace};
    use snforge_std::{
        CheatSpan, EventSpyAssertionsTrait, EventSpyTrait, EventsFilterTrait, cheat_caller_address, spy_events,
        start_cheat_block_timestamp_global,
    };
    use starknet::{ContractAddress, get_block_timestamp};
    use wadray::{WAD_ONE, Wad};

    // An unconfigured pair, so probe tests control every Pragma response
    const TEST_PAIR_ID: felt252 = 'TST/USD';

    const ONE_DAY: u64 = 24 * 60 * 60;

    //
    // Tests - Deployment and setters
    //

    #[test]
    fn test_independent_setup() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentAdapterDispatcher { contract_address: cfg.independent };
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };

        let independent_ac = IAccessControlDispatcher { contract_address: cfg.independent };
        assert_eq!(independent_ac.get_admin(), independent_utils::IND_ADMIN, "wrong admin");
        assert_eq!(
            independent_ac.get_roles(independent_utils::IND_ADMIN),
            independent_adapter_roles::ADMIN,
            "wrong admin role",
        );

        assert_eq!(adapter.get_name(), 'Independent', "wrong name");
        assert_eq!(independent.get_ekubo_oracle(), cfg.ekubo, "wrong ekubo oracle");

        let thresholds = independent.get_price_validity_thresholds();
        assert_eq!(thresholds.freshness, independent_utils::FRESHNESS, "wrong freshness");
        assert_eq!(thresholds.sources, pragma_utils::SOURCES_THRESHOLD, "wrong sources");

        let pair_settings = independent.get_pair_settings(cfg.eth);
        assert_eq!(pair_settings.pair_id, ETH_USD_PAIR_ID, "wrong pair id");

        assert_eq!(independent.get_epsilon(), independent_utils::EPSILON.into(), "wrong epsilon");
    }

    #[test]
    #[should_panic(expected: 'Caller missing role')]
    fn test_set_pair_settings_unauthorized() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentAdapterDispatcher { contract_address: cfg.independent };

        cheat_caller_address(cfg.independent, common::BAD_GUY, CheatSpan::TargetCalls(1));
        independent.set_pair_settings(cfg.eth, independent_utils::eth_pair_settings());
    }

    #[test]
    #[should_panic(expected: 'Caller missing role')]
    fn test_set_epsilon_unauthorized() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentAdapterDispatcher { contract_address: cfg.independent };

        cheat_caller_address(cfg.independent, common::BAD_GUY, CheatSpan::TargetCalls(1));
        independent.set_epsilon(independent_utils::EPSILON.into());
    }

    #[test]
    #[should_panic(expected: 'Caller missing role')]
    fn test_set_price_validity_thresholds_unauthorized() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentAdapterDispatcher { contract_address: cfg.independent };

        cheat_caller_address(cfg.independent, common::BAD_GUY, CheatSpan::TargetCalls(1));
        independent.set_price_validity_thresholds(independent_utils::FRESHNESS, pragma_utils::SOURCES_THRESHOLD);
    }

    #[test]
    #[should_panic(expected: 'Caller missing role')]
    fn test_set_ekubo_oracle_unauthorized() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentAdapterDispatcher { contract_address: cfg.independent };

        cheat_caller_address(cfg.independent, common::BAD_GUY, CheatSpan::TargetCalls(1));
        independent.set_ekubo_oracle(cfg.ekubo);
    }

    //
    // Tests - fetch
    //

    // fetch is restricted to the Seer's role, as the Native adapter's is
    #[test]
    #[should_panic(expected: 'Caller missing role')]
    fn test_fetch_requires_fetch_role() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };

        cheat_caller_address(cfg.independent, common::BAD_GUY, CheatSpan::TargetCalls(1));
        common::fetch_one(adapter, cfg.eth).unwrap();
    }

    // Valid Pragma + Ekubo within epsilon: candidate is the Pragma price, exempt from the guard
    #[test]
    fn test_fetch_agreement_exempt() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };

        let pragma_price: Wad = (2000 * WAD_ONE).into();
        // 2% above Pragma, within the 3% epsilon
        let ekubo_price: Wad = (2040 * WAD_ONE).into();
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, cfg.eth, pragma_price, get_block_timestamp());
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, ekubo_price);

        let (price, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(price, pragma_price, "wrong price");
        assert_eq!(directive, BoundDirective::Exempt, "wrong directive");
    }

    // Valid Pragma + Ekubo beyond epsilon: the candidate is ALWAYS Pragma's pessimistic
    // min(spot, 7d TWAP) — never the Ekubo value
    #[test]
    fn test_fetch_dissent_candidate_is_pragma_min() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };

        let spot_price: Wad = (2000 * WAD_ONE).into();
        let twap: Wad = (1900 * WAD_ONE).into();
        let ekubo_price: Wad = (3000 * WAD_ONE).into();
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, cfg.eth, spot_price, get_block_timestamp());
        // overwrite the TWAP leg so that it is the lower of the two Pragma legs
        cfg
            .mock_pragma
            .next_calculate_twap(
                ETH_USD_PAIR_ID, (pragma_utils::convert_price_to_pragma_scale(twap), PRAGMA_DECIMALS.into()),
            );
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, ekubo_price);
        let mut spy = spy_events();

        let (price, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        // min(spot, twap) proves both the min and that the source is Pragma, not Ekubo
        assert_eq!(price, twap, "candidate should be pragma min");
        assert_eq!(directive, BoundDirective::Standard, "wrong directive");

        spy
            .assert_emitted(
                @array![
                    (
                        cfg.independent,
                        independent_contract::Event::EpsilonExceeded(
                            independent_contract::EpsilonExceeded {
                                asset: cfg.eth, pragma_spot_price: spot_price, ekubo_spot_price: ekubo_price,
                            },
                        ),
                    ),
                ],
            );
    }

    // The sources are compared on their spot prices: Ekubo's within epsilon of Pragma's exempts Pragma's
    // pessimistic price, though the TWAPs pull the two pessimistic prices more than epsilon apart
    #[test]
    fn test_fetch_agreement_compares_spot_prices() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };

        let pragma_twap: Wad = (1800 * WAD_ONE).into();
        mock_eth_spot_and_twap(cfg, (2000 * WAD_ONE).into(), pragma_twap);
        // Ekubo's spot 2% above Pragma's, its pessimistic price 1900, 5.6% above Pragma's 1800
        set_ekubo_eth_prices(cfg, (2040 * WAD_ONE).into(), (1900 * WAD_ONE).into());

        let (price, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(price, pragma_twap, "candidate should be pragma min");
        assert_eq!(directive, BoundDirective::Exempt, "spot prices should agree");
    }

    // Pessimistic prices within epsilon grant nothing when the spot prices are not: Ekubo's spot 10%
    // above Pragma's, while the TWAPs pull the pessimistic prices within 0.5% of each other
    #[test]
    fn test_fetch_dissent_compares_spot_prices() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };

        let pragma_spot: Wad = (2000 * WAD_ONE).into();
        let pragma_twap: Wad = (1900 * WAD_ONE).into();
        let ekubo_spot: Wad = (2200 * WAD_ONE).into();
        mock_eth_spot_and_twap(cfg, pragma_spot, pragma_twap);
        set_ekubo_eth_prices(cfg, ekubo_spot, (1910 * WAD_ONE).into());
        let mut spy = spy_events();

        let (price, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(price, pragma_twap, "candidate should be pragma min");
        assert_eq!(directive, BoundDirective::Standard, "spot prices should disagree");

        spy
            .assert_emitted(
                @array![
                    (
                        cfg.independent,
                        independent_contract::Event::EpsilonExceeded(
                            independent_contract::EpsilonExceeded {
                                asset: cfg.eth, pragma_spot_price: pragma_spot, ekubo_spot_price: ekubo_spot,
                            },
                        ),
                    ),
                ],
            );
    }

    // The tolerance is inclusive and a fraction of Pragma's spot price: Ekubo's spot exactly epsilon (3%)
    // of it away on either side still agrees, and the next whole unit out does not
    #[test]
    fn test_fetch_epsilon_boundary() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, cfg.eth, (2000 * WAD_ONE).into(), get_block_timestamp());

        let cases: Span<(u128, BoundDirective)> = array![
            (2060, BoundDirective::Exempt),
            (2061, BoundDirective::Standard),
            (1940, BoundDirective::Exempt),
            (1939, BoundDirective::Standard),
        ]
            .span();
        for case in cases {
            let (ekubo_spot, expected): (u128, BoundDirective) = *case;
            ekubo_utils::set_uniform_wad_price(
                cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, (ekubo_spot * WAD_ONE).into(),
            );

            let (_, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
            assert!(directive == expected, "wrong directive at Ekubo spot {}", ekubo_spot);
        }
    }

    // ETH's Ekubo quotes at `spot` over the spot window and at `twap` over the TWAP duration
    fn set_ekubo_eth_prices(cfg: IndependentTestConfig, spot: Wad, twap: Wad) {
        ekubo_utils::set_uniform_wad_price_for_period(
            cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, spot, SPOT_TWAP_DURATION,
        );
        ekubo_utils::set_uniform_wad_price_for_period(
            cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, twap, ekubo_utils::EKUBO_TWAP_DURATION,
        );
    }

    // Invalid Pragma (valid sources gone stale past the freshness window): Ekubo prices,
    // but a lone unvalidated source may never move the price up
    #[test]
    fn test_fetch_invalid_stale_pragma_freezes_up() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };

        let spot_price: Wad = (2000 * WAD_ONE).into();
        let ekubo_price: Wad = (2500 * WAD_ONE).into();
        let update_ts: u64 = get_block_timestamp();
        // valid sources, but staleness alone invalidates the reading after the warp
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, cfg.eth, spot_price, update_ts);
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, ekubo_price);

        start_cheat_block_timestamp_global(update_ts + independent_utils::FRESHNESS + 60);

        let mut spy = spy_events();

        let (price, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(price, ekubo_price, "wrong price");
        assert_eq!(directive, BoundDirective::UpFrozen, "wrong directive");

        spy
            .assert_emitted(
                @array![
                    (
                        cfg.independent,
                        independent_contract::Event::InvalidSpotPriceUpdate(
                            independent_contract::InvalidSpotPriceUpdate {
                                pair_id: ETH_USD_PAIR_ID,
                                aggregation_mode: AggregationMode::Median,
                                pragma_price: pragma_utils::convert_price_to_pragma_scale(spot_price),
                                pragma_decimals: PRAGMA_DECIMALS.into(),
                                pragma_last_updated_ts: update_ts,
                                pragma_num_sources: pragma_utils::DEFAULT_NUM_SOURCES,
                            },
                        ),
                    ),
                ],
            );
    }

    // Invalid Pragma: the candidate is Ekubo's pessimistic min(spot, TWAP), whichever of the two is lower
    #[test]
    fn test_fetch_invalid_pragma_candidate_is_ekubo_min() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };
        independent_utils::mock_invalid_sources_update(cfg.mock_pragma, (2050 * WAD_ONE).into(), get_block_timestamp());

        let lower: Wad = (2000 * WAD_ONE).into();
        let higher: Wad = (2100 * WAD_ONE).into();

        set_ekubo_eth_prices(cfg, higher, lower);
        let result = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(result, (lower, BoundDirective::UpFrozen), "wrong result below spot");

        set_ekubo_eth_prices(cfg, lower, higher);
        let result = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(result, (lower, BoundDirective::UpFrozen), "wrong result below TWAP");
    }

    // Freshness is inclusive: a reading exactly `freshness` old is still valid (agreement
    // exempts it), and one second older is stale (single source, upside frozen)
    #[test]
    fn test_fetch_freshness_boundary() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };

        let price: Wad = (2000 * WAD_ONE).into();
        let update_ts: u64 = get_block_timestamp();
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, cfg.eth, price, update_ts);
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, price);

        start_cheat_block_timestamp_global(update_ts + independent_utils::FRESHNESS);
        let (_, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(directive, BoundDirective::Exempt, "edge reading should be valid");

        start_cheat_block_timestamp_global(update_ts + independent_utils::FRESHNESS + 1);
        let (_, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(directive, BoundDirective::UpFrozen, "stale reading should freeze");
    }

    // The sources threshold is inclusive: a reading aggregating exactly `sources` publishers is
    // valid (agreement exempts it), and one publisher short is sub-floor (single source, upside
    // frozen)
    #[test]
    fn test_fetch_sources_boundary() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentAdapterDispatcher { contract_address: cfg.independent };
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };

        let price: Wad = (2000 * WAD_ONE).into();
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, cfg.eth, price, get_block_timestamp());
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, price);

        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        independent.set_price_validity_thresholds(independent_utils::FRESHNESS, pragma_utils::DEFAULT_NUM_SOURCES);
        let (_, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(directive, BoundDirective::Exempt, "edge reading should be valid");

        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        independent.set_price_validity_thresholds(independent_utils::FRESHNESS, pragma_utils::DEFAULT_NUM_SOURCES + 1);
        let (_, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(directive, BoundDirective::UpFrozen, "sub-floor reading should freeze");
    }

    // Invalid Pragma + all Ekubo legs zero: no usable price at all
    #[test]
    fn test_fetch_no_usable_price() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };

        independent_utils::mock_invalid_sources_update(cfg.mock_pragma, (2000 * WAD_ONE).into(), get_block_timestamp());
        set_ekubo_eth_prices(cfg, Zero::zero(), Zero::zero());

        let mut spy = spy_events();
        let result = common::fetch_one(adapter, cfg.eth);
        assert(result.is_err(), 'fetch should fail');
        assert_eq!(result.unwrap_err(), 'IND: No usable price', "wrong err");

        spy
            .assert_emitted(
                @array![
                    (
                        cfg.independent,
                        independent_contract::Event::InvalidEkuboPriceUpdate(
                            independent_contract::InvalidEkuboPriceUpdate {
                                asset: cfg.eth, spot_price: Zero::zero(), twap: Zero::zero(),
                            },
                        ),
                    ),
                ],
            );
    }

    // Valid Pragma with a dead Ekubo window (the listing invariant — every Independent yang
    // has an extension pool — violated): the price is Pragma's pessimistic min, never exempt
    // from the guard, and the report carries each window's price. Here the spot window is dead
    // and the TWAP one is not, so a window mix-up shows
    #[test]
    fn test_fetch_valid_pragma_dead_ekubo_window() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };

        let pragma_price: Wad = (2000 * WAD_ONE).into();
        let ekubo_twap: Wad = (2001 * WAD_ONE).into();
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, cfg.eth, pragma_price, get_block_timestamp());
        set_ekubo_eth_prices(cfg, Zero::zero(), ekubo_twap);

        let mut spy = spy_events();

        let (price, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(price, pragma_price, "wrong price");
        assert_eq!(directive, BoundDirective::Standard, "wrong directive");

        spy
            .assert_emitted(
                @array![
                    (
                        cfg.independent,
                        independent_contract::Event::InvalidEkuboPriceUpdate(
                            independent_contract::InvalidEkuboPriceUpdate {
                                asset: cfg.eth, spot_price: Zero::zero(), twap: ekubo_twap,
                            },
                        ),
                    ),
                ],
            );
    }

    // NSTR regression, now also the freeze proof: a sub-floor (too few sources) reading with
    // the pool nudged within epsilon of it must NEVER produce an agreement exemption — the
    // invalid reading is no verification baseline, so the upside freezes outright
    #[test]
    fn test_fetch_sub_floor_sources_never_exempt() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };

        let spot_price: Wad = (2000 * WAD_ONE).into();
        // nudged to within 0.5% of the invalid spot
        let ekubo_price: Wad = (2010 * WAD_ONE).into();
        independent_utils::mock_invalid_sources_update(cfg.mock_pragma, spot_price, get_block_timestamp());
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, ekubo_price);

        let (price, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(price, ekubo_price, "wrong price");
        assert_eq!(directive, BoundDirective::UpFrozen, "wrong directive");
    }

    // An invalid reading is set aside before its conversion to a Wad, so one whose price overflows the
    // conversion, or one with more than 18 decimals, is reported as Pragma gave it and the Ekubo leg
    // prices, where the conversion would abort the update
    #[test]
    fn test_fetch_invalid_reading_reported_unconverted() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };
        let ekubo_price: Wad = (2000 * WAD_ONE).into();
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, ekubo_price);

        let readings: Span<(u128, u32)> = array![(Bounded::<u128>::MAX, PRAGMA_DECIMALS.into()), (WAD_ONE, 19)].span();
        for reading in readings {
            let (pragma_price, pragma_decimals): (u128, u32) = *reading;
            let response = PragmaPricesResponse {
                price: pragma_price,
                decimals: pragma_decimals,
                last_updated_timestamp: get_block_timestamp(),
                num_sources_aggregated: pragma_utils::SOURCES_THRESHOLD - 1,
                expiration_timestamp: Option::None,
            };
            cfg.mock_pragma.next_get_data(ETH_USD_PAIR_ID, response);
            let mut spy = spy_events();

            let result = common::fetch_one(adapter, cfg.eth).unwrap();
            assert_eq!(result, (ekubo_price, BoundDirective::UpFrozen), "wrong result");

            spy
                .assert_emitted(
                    @array![
                        (
                            cfg.independent,
                            independent_contract::Event::InvalidSpotPriceUpdate(
                                independent_contract::InvalidSpotPriceUpdate {
                                    pair_id: ETH_USD_PAIR_ID,
                                    aggregation_mode: AggregationMode::Median,
                                    pragma_price,
                                    pragma_decimals,
                                    pragma_last_updated_ts: get_block_timestamp(),
                                    pragma_num_sources: pragma_utils::SOURCES_THRESHOLD - 1,
                                },
                            ),
                        ),
                    ],
                );
        }
    }

    // A reading valid by sources and freshness can still carry a magnitude no Wad may hold, or
    // decimals past 18: reported as Pragma gave it, as an invalid one is, and the Ekubo leg prices.
    // Before the checked conversion this aborted the update for every yang
    #[test]
    fn test_fetch_valid_reading_past_usable_magnitude_prices_from_ekubo() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };
        let ekubo_price: Wad = (2000 * WAD_ONE).into();
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, ekubo_price);

        let readings: Span<(u128, u32)> = array![
            (10000000000000000000000000000000_u128, 18), // past the usable bound, though it fits a Wad
            (Bounded::<u128>::MAX, PRAGMA_DECIMALS.into()), // past the Wad ceiling itself
            (WAD_ONE, 19) // decimals past 18
        ]
            .span();
        for reading in readings {
            let (pragma_price, pragma_decimals): (u128, u32) = *reading;
            let response = PragmaPricesResponse {
                price: pragma_price,
                decimals: pragma_decimals,
                last_updated_timestamp: get_block_timestamp(),
                num_sources_aggregated: pragma_utils::DEFAULT_NUM_SOURCES,
                expiration_timestamp: Option::None,
            };
            cfg.mock_pragma.next_get_data(ETH_USD_PAIR_ID, response);
            let mut spy = spy_events();

            let result = common::fetch_one(adapter, cfg.eth).unwrap();
            assert_eq!(result, (ekubo_price, BoundDirective::UpFrozen), "wrong result");

            spy
                .assert_emitted(
                    @array![
                        (
                            cfg.independent,
                            independent_contract::Event::InvalidSpotPriceUpdate(
                                independent_contract::InvalidSpotPriceUpdate {
                                    pair_id: ETH_USD_PAIR_ID,
                                    aggregation_mode: AggregationMode::Median,
                                    pragma_price,
                                    pragma_decimals,
                                    pragma_last_updated_ts: get_block_timestamp(),
                                    pragma_num_sources: pragma_utils::DEFAULT_NUM_SOURCES,
                                },
                            ),
                        ),
                    ],
                );
        }
    }

    // A TWAP whose magnitude no Wad may hold reads as zero, which prices from the Ekubo leg as a
    // reading without a usable TWAP does. Before the checked conversion this aborted the update
    #[test]
    fn test_fetch_twap_past_usable_magnitude_prices_from_ekubo() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };
        let price: Wad = (2000 * WAD_ONE).into();
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, cfg.eth, price, get_block_timestamp());
        cfg.mock_pragma.next_calculate_twap(ETH_USD_PAIR_ID, (100000000000000000000000_u128, PRAGMA_DECIMALS.into()));
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, price);
        let mut spy = spy_events();

        let result = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(result, (price, BoundDirective::UpFrozen), "wrong result");

        spy
            .assert_emitted(
                @array![
                    (
                        cfg.independent,
                        independent_contract::Event::InvalidTwapUpdate(
                            independent_contract::InvalidTwapUpdate {
                                pair_id: ETH_USD_PAIR_ID, aggregation_mode: AggregationMode::Median,
                            },
                        ),
                    ),
                ],
            );
    }

    // A zero TWAP is no price, as Pragma's TWAP is zero only if every checkpoint in its window is: the
    // reading is invalid though the spot prices agree, and the Ekubo leg prices with the upside frozen
    #[test]
    fn test_fetch_zero_twap_prices_from_ekubo() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };
        let price: Wad = (2000 * WAD_ONE).into();
        mock_eth_spot_and_twap(cfg, price, Zero::zero());
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, price);
        let mut spy = spy_events();

        let result = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(result, (price, BoundDirective::UpFrozen), "wrong result");

        spy
            .assert_emitted(
                @array![
                    (
                        cfg.independent,
                        independent_contract::Event::InvalidTwapUpdate(
                            independent_contract::InvalidTwapUpdate {
                                pair_id: ETH_USD_PAIR_ID, aggregation_mode: AggregationMode::Median,
                            },
                        ),
                    ),
                ],
            );
    }

    // A zero spot price is a price: it never agrees with the Ekubo leg, so it is the candidate under
    // `Standard`, for the guard to bound
    #[test]
    fn test_fetch_zero_spot_price_is_disputed() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };
        let price: Wad = (2000 * WAD_ONE).into();
        mock_eth_spot_and_twap(cfg, Zero::zero(), price);
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, price);

        let result = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(result, (Zero::zero(), BoundDirective::Standard), "wrong result");
    }

    #[test]
    fn test_fetch_unknown_asset() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };

        let unknown = common::wbtc_token_deploy(Option::None);

        let result = common::fetch_one(adapter, unknown);
        assert(result.is_err(), 'fetch should fail');
        assert_eq!(result.unwrap_err(), 'IND: Unknown asset', "wrong err");
    }

    // One call prices a batch: an unknown asset needs no Ekubo leg, and each known asset is judged
    // against its own Ekubo price, in input order
    #[test]
    fn test_fetch_batch_results_in_input_order() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };
        let unknown: ContractAddress = common::deploy_token(
            'Unknown', 'UNK', 18, WAD_ONE.into(), common::ADMIN, Option::None,
        );

        // WBTC: valid Pragma, Ekubo 5% above it (beyond the 3% epsilon)
        let wbtc: ContractAddress = common::wbtc_token_deploy(Option::None);
        let wbtc_pragma: Wad = (20000 * WAD_ONE).into();
        let wbtc_ekubo: Wad = (21000 * WAD_ONE).into();
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, wbtc, wbtc_pragma, get_block_timestamp());
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, wbtc, cfg.quote_tokens, wbtc_ekubo);
        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        IIndependentAdapterDispatcher { contract_address: cfg.independent }
            .set_pair_settings(
                wbtc, PairSettings { pair_id: WBTC_USD_PAIR_ID, aggregation_mode: AggregationMode::Median },
            );

        // ETH: valid Pragma and Ekubo agreeing
        let eth_price: Wad = (2000 * WAD_ONE).into();
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, cfg.eth, eth_price, get_block_timestamp());
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, eth_price);

        let mut spy = spy_events();
        let results = common::fetch_all(adapter, array![unknown, wbtc, cfg.eth].span());

        assert_eq!(results.len(), 3, "wrong result count");
        assert_eq!((*results.at(0)).unwrap_err(), 'IND: Unknown asset', "unknown should fail");
        assert_eq!((*results.at(1)).unwrap(), (wbtc_pragma, BoundDirective::Standard), "wrong wbtc result");
        assert_eq!((*results.at(2)).unwrap(), (eth_price, BoundDirective::Exempt), "wrong eth result");
        spy
            .assert_emitted(
                @array![
                    (
                        cfg.independent,
                        independent_contract::Event::EpsilonExceeded(
                            independent_contract::EpsilonExceeded {
                                asset: wbtc, pragma_spot_price: wbtc_pragma, ekubo_spot_price: wbtc_ekubo,
                            },
                        ),
                    ),
                ],
            );
    }

    // Assets sharing a pair share one Pragma reading of it, spot and TWAP, and each is still judged
    // against its own Ekubo leg; the same pair ID under another aggregation mode is another reading,
    // and the median pairs' spot readings come from one batched call
    #[test]
    fn test_fetch_shared_pair_read_once() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };
        let unknown: ContractAddress = common::deploy_token(
            'Unknown', 'UNK', 18, WAD_ONE.into(), common::ADMIN, Option::None,
        );

        // WETH shares ETH's pair, its Ekubo leg 5% above Pragma (beyond the 3% epsilon); METH shares
        // the pair ID under the mean
        let eth_price: Wad = (2000 * WAD_ONE).into();
        let weth_ekubo: Wad = (2100 * WAD_ONE).into();
        let weth: ContractAddress = common::deploy_token(
            'Wrapped Ether', 'WETH', 18, WAD_ONE.into(), common::ADMIN, Option::None,
        );
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, weth, cfg.quote_tokens, weth_ekubo);
        set_pair_settings(cfg, weth, independent_utils::eth_pair_settings());
        let meth: ContractAddress = common::deploy_token(
            'Mean Ether', 'METH', 18, WAD_ONE.into(), common::ADMIN, Option::None,
        );
        let mean_settings = PairSettings {
            aggregation_mode: AggregationMode::Mean, ..independent_utils::eth_pair_settings(),
        };
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, meth, cfg.quote_tokens, eth_price);
        set_pair_settings(cfg, meth, mean_settings);

        let wbtc: ContractAddress = common::wbtc_token_deploy(Option::None);
        let wbtc_price: Wad = (20000 * WAD_ONE).into();
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, wbtc, wbtc_price, get_block_timestamp());
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, wbtc, cfg.quote_tokens, wbtc_price);
        set_pair_settings(
            cfg, wbtc, PairSettings { pair_id: WBTC_USD_PAIR_ID, aggregation_mode: AggregationMode::Median },
        );

        pragma_utils::mock_valid_price_update(cfg.mock_pragma, cfg.eth, eth_price, get_block_timestamp());
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, eth_price);

        let results = common::fetch_all(adapter, array![cfg.eth, unknown, weth, wbtc, cfg.eth, meth].span());

        // ETH/USD and WBTC/USD under the median in one batched spot read, ETH/USD under the mean in its
        // own, and one TWAP reading each
        let trace: CallTrace = get_call_trace();
        let fetch_call: @CallTrace = trace.nested_calls.at(trace.nested_calls.len() - 1);
        assert_eq!(*fetch_call.entry_point.entry_point_selector, selector!("fetch"), "not the fetch call");
        let mock_pragma: ContractAddress = cfg.mock_pragma.contract_address;
        assert_eq!(
            common::count_calls(fetch_call, mock_pragma, selector!("get_data_median_multi")), 1, "wrong median reads",
        );
        assert_eq!(common::count_calls(fetch_call, mock_pragma, selector!("get_data")), 1, "wrong other spot reads");
        assert_eq!(common::count_calls(fetch_call, mock_pragma, selector!("calculate_twap")), 3, "wrong TWAP reads");

        assert_eq!(results.len(), 6, "wrong result count");
        assert_eq!((*results.at(0)).unwrap(), (eth_price, BoundDirective::Exempt), "wrong eth result");
        assert_eq!((*results.at(1)).unwrap_err(), 'IND: Unknown asset', "unknown should fail");
        assert_eq!((*results.at(2)).unwrap(), (eth_price, BoundDirective::Standard), "wrong weth result");
        assert_eq!((*results.at(3)).unwrap(), (wbtc_price, BoundDirective::Exempt), "wrong wbtc result");
        assert_eq!((*results.at(4)).unwrap(), (eth_price, BoundDirective::Exempt), "wrong repeated eth result");
        assert_eq!((*results.at(5)).unwrap(), (eth_price, BoundDirective::Exempt), "wrong meth result");
    }

    // A shared pair's invalid reading is reported once, and each asset on it prices from its own
    // Ekubo leg with the upside frozen
    #[test]
    fn test_fetch_shared_invalid_pair_reported_once() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };
        let eth_ekubo: Wad = (2010 * WAD_ONE).into();
        let weth_ekubo: Wad = (1990 * WAD_ONE).into();
        let weth: ContractAddress = common::deploy_token(
            'Wrapped Ether', 'WETH', 18, WAD_ONE.into(), common::ADMIN, Option::None,
        );
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, weth, cfg.quote_tokens, weth_ekubo);
        set_pair_settings(cfg, weth, independent_utils::eth_pair_settings());

        independent_utils::mock_invalid_sources_update(cfg.mock_pragma, (2000 * WAD_ONE).into(), get_block_timestamp());
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, eth_ekubo);

        let mut spy = spy_events();
        let results = common::fetch_all(adapter, array![cfg.eth, weth].span());

        assert_eq!((*results.at(0)).unwrap(), (eth_ekubo, BoundDirective::UpFrozen), "wrong eth result");
        assert_eq!((*results.at(1)).unwrap(), (weth_ekubo, BoundDirective::UpFrozen), "wrong weth result");

        let events = spy.get_events().emitted_by(cfg.independent).events;
        let mut reports: u32 = 0;
        for emitted in events.span() {
            let (_, event) = emitted;
            if *event.keys.at(0) == selector!("InvalidSpotPriceUpdate") {
                reports += 1;
            }
        }
        assert_eq!(reports, 1, "invalid reading not reported once");
    }

    // In the conversion-rate mode Pragma's `get_data` calls the vault of the liquid staking token, and reverts when
    // that call does or the price it derives from the vault's rate is zero. The asset prices from Pragma while the
    // read answers. Once it reverts, the read answers as a pair Pragma does not serve: the asset prices from its
    // Ekubo leg with the upside frozen, its reading is reported as zero, and every other asset prices as before
    #[test]
    fn test_fetch_reverting_conversion_read_prices_from_ekubo() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };
        let pragma_price: Wad = (2000 * WAD_ONE).into();
        let ekubo_price: Wad = (1990 * WAD_ONE).into();
        mock_eth_spot_and_twap(cfg, pragma_price, pragma_price);
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, pragma_price);
        let vault_asset: ContractAddress = add_asset_on_pair(
            cfg, XSTRK_USD_PAIR_ID, AggregationMode::ConversionRate, pragma_price, pragma_price,
        );
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, vault_asset, cfg.quote_tokens, ekubo_price);
        let assets: Span<ContractAddress> = array![cfg.eth, vault_asset].span();

        assert_eq!(
            (*common::fetch_all(adapter, assets).at(1)).unwrap(),
            (pragma_price, BoundDirective::Exempt),
            "wrong result before the revert",
        );

        cfg.mock_pragma.set_get_data_reverts(XSTRK_USD_PAIR_ID, true);
        let mut spy = spy_events();
        let results = common::fetch_all(adapter, assets);
        assert_eq!((*results.at(0)).unwrap(), (pragma_price, BoundDirective::Exempt), "wrong result beside the revert");
        assert_eq!((*results.at(1)).unwrap(), (ekubo_price, BoundDirective::UpFrozen), "wrong result of the revert");

        spy
            .assert_emitted(
                @array![
                    (
                        cfg.independent,
                        independent_contract::Event::InvalidSpotPriceUpdate(
                            independent_contract::InvalidSpotPriceUpdate {
                                pair_id: XSTRK_USD_PAIR_ID,
                                aggregation_mode: AggregationMode::ConversionRate,
                                pragma_price: 0,
                                pragma_decimals: 0,
                                pragma_last_updated_ts: 0,
                                pragma_num_sources: 0,
                            },
                        ),
                    ),
                ],
            );
    }

    // ETH/USD checkpoints a day before the TWAP window opens, a day into it and a day ago: the window
    // starts at the first and moves on to the second a day from now
    fn mock_eth_checkpoints(cfg: IndependentTestConfig) {
        let window_start: u64 = get_block_timestamp() - independent_contract::PRAGMA_TWAP_DURATION;
        cfg.mock_pragma.next_checkpoint(ETH_USD_PAIR_ID, window_start - ONE_DAY);
        cfg.mock_pragma.next_checkpoint(ETH_USD_PAIR_ID, window_start + ONE_DAY);
        cfg.mock_pragma.next_checkpoint(ETH_USD_PAIR_ID, get_block_timestamp() - ONE_DAY);
    }

    // A fresh ETH/USD spot reading, with Pragma's TWAP set to `twap`
    fn mock_eth_spot_and_twap(cfg: IndependentTestConfig, spot: Wad, twap: Wad) {
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, cfg.eth, spot, get_block_timestamp());
        cfg
            .mock_pragma
            .next_calculate_twap(
                ETH_USD_PAIR_ID, (pragma_utils::convert_price_to_pragma_scale(twap), PRAGMA_DECIMALS.into()),
            );
    }

    fn fetch_eth_price(cfg: IndependentTestConfig) -> Wad {
        let (price, _) = common::fetch_one(IClassAdapterDispatcher { contract_address: cfg.independent }, cfg.eth)
            .unwrap();

        price
    }

    // A pair's TWAP depends only on the checkpoints at its window's ends, so its reading is reused
    // until Pragma adds a checkpoint, though Pragma's TWAP is set to move in between
    #[test]
    fn test_fetch_reuses_twap_until_new_checkpoint() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        mock_eth_checkpoints(cfg);
        let spot: Wad = (2000 * WAD_ONE).into();
        let first_twap: Wad = (1900 * WAD_ONE).into();
        let second_twap: Wad = (1800 * WAD_ONE).into();
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, spot);

        mock_eth_spot_and_twap(cfg, spot, first_twap);
        assert_eq!(fetch_eth_price(cfg), first_twap, "wrong first TWAP");

        start_cheat_block_timestamp_global(get_block_timestamp() + 60 * 60);
        mock_eth_spot_and_twap(cfg, spot, second_twap);
        assert_eq!(fetch_eth_price(cfg), first_twap, "TWAP not reused");

        cfg.mock_pragma.next_checkpoint(ETH_USD_PAIR_ID, get_block_timestamp());
        assert_eq!(fetch_eth_price(cfg), second_twap, "TWAP not read after a new checkpoint");
    }

    // The reading also expires, without a new checkpoint, at the second the window's start reaches
    // the next checkpoint
    #[test]
    fn test_fetch_rereads_twap_when_window_start_moves() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        mock_eth_checkpoints(cfg);
        let now: u64 = get_block_timestamp();
        let spot: Wad = (2000 * WAD_ONE).into();
        let first_twap: Wad = (1900 * WAD_ONE).into();
        let second_twap: Wad = (1800 * WAD_ONE).into();
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, spot);

        mock_eth_spot_and_twap(cfg, spot, first_twap);
        assert_eq!(fetch_eth_price(cfg), first_twap, "wrong first TWAP");

        start_cheat_block_timestamp_global(now + ONE_DAY - 1);
        mock_eth_spot_and_twap(cfg, spot, second_twap);
        assert_eq!(fetch_eth_price(cfg), first_twap, "TWAP not reused before the move");

        start_cheat_block_timestamp_global(now + ONE_DAY);
        mock_eth_spot_and_twap(cfg, spot, second_twap);
        assert_eq!(fetch_eth_price(cfg), second_twap, "TWAP not read when the window moved");
    }

    // `before` checkpoints of `pair_id` a minute apart up to the TWAP window's start, the last of them the
    // window's first, and `after` more a minute apart inside the window
    fn mock_window_checkpoints(cfg: IndependentTestConfig, pair_id: felt252, before: u64, after: u64) {
        let window_start: u64 = get_block_timestamp() - independent_contract::PRAGMA_TWAP_DURATION;
        let mut timestamp: u64 = window_start - before * 60;
        for _ in 0..before + after {
            timestamp += 60;
            cfg.mock_pragma.next_checkpoint(pair_id, timestamp);
        }
    }

    // Calls to Pragma's TWAP within the test's last call, which entered the adapter at `entry_point`
    fn count_twap_reads_in_last_call(cfg: IndependentTestConfig, entry_point: felt252) -> u32 {
        let trace: CallTrace = get_call_trace();
        let last_call: @CallTrace = trace.nested_calls.at(trace.nested_calls.len() - 1);
        assert_eq!(*last_call.entry_point.entry_point_selector, entry_point, "not the expected call");

        common::count_calls(last_call, cfg.mock_pragma.contract_address, selector!("calculate_twap"))
    }

    // A window with more checkpoints after its first than the adapter reads is not read, as its read
    // could take more gas than a transaction may use. On a pair without a reading to stand in for the
    // window's TWAP, the spot price is the candidate, under `Standard` though the venues agree, and the
    // window is reported with both its ends and the most checkpoints its read could take
    #[test]
    fn test_fetch_skips_twap_of_window_past_checkpoint_cap() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let cap: u64 = independent_contract::MAX_TWAP_WINDOW_CHECKPOINTS;
        mock_window_checkpoints(cfg, ETH_USD_PAIR_ID, 1, cap + 1);
        let spot: Wad = (2000 * WAD_ONE).into();
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, spot);
        mock_eth_spot_and_twap(cfg, spot, (1900 * WAD_ONE).into());

        let mut spy = spy_events();
        let result = common::fetch_one(IClassAdapterDispatcher { contract_address: cfg.independent }, cfg.eth);
        assert_eq!(result.unwrap(), (spot, BoundDirective::Standard), "wrong result past the cap");
        assert_eq!(count_twap_reads_in_last_call(cfg, selector!("fetch")), 0, "window past the cap read");

        spy
            .assert_emitted(
                @array![
                    (
                        cfg.independent,
                        independent_contract::Event::TwapWindowCheckpointsExceeded(
                            independent_contract::TwapWindowCheckpointsExceeded {
                                pair_id: ETH_USD_PAIR_ID,
                                aggregation_mode: AggregationMode::Median,
                                window_start_index: 0,
                                latest_checkpoint_index: cap + 1,
                                max_window_checkpoints: cap,
                            },
                        ),
                    ),
                ],
            );
    }

    // A window past the cap is not read, and the pair's last reading stands in for its TWAP: the candidate
    // stays the lower of the spot price and that reading, so a spot price that rises past the reading is
    // held at it, and the guard bounds it though the venues agree
    #[test]
    fn test_fetch_window_past_checkpoint_cap_takes_last_twap_reading() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };
        let cap: u64 = independent_contract::MAX_TWAP_WINDOW_CHECKPOINTS;
        mock_window_checkpoints(cfg, ETH_USD_PAIR_ID, 1, cap);
        let spot: Wad = (2000 * WAD_ONE).into();
        let last_twap: Wad = (1900 * WAD_ONE).into();
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, spot);
        mock_eth_spot_and_twap(cfg, spot, last_twap);
        assert_eq!(
            common::fetch_one(adapter, cfg.eth).unwrap(),
            (last_twap, BoundDirective::Exempt),
            "wrong result at the cap",
        );

        // one more checkpoint takes the window past the cap, and both venues' spot prices rise above
        // the reading; Pragma's TWAP has risen too, and is not read
        cfg.mock_pragma.next_checkpoint(ETH_USD_PAIR_ID, get_block_timestamp());
        let higher_spot: Wad = (2500 * WAD_ONE).into();
        let unread_twap: Wad = (2400 * WAD_ONE).into();
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, higher_spot);
        mock_eth_spot_and_twap(cfg, higher_spot, unread_twap);

        let mut spy = spy_events();
        let result = common::fetch_one(adapter, cfg.eth);
        assert_eq!(result.unwrap(), (last_twap, BoundDirective::Standard), "wrong result past the cap");
        assert_eq!(count_twap_reads_in_last_call(cfg, selector!("fetch")), 0, "window past the cap read");

        spy
            .assert_emitted(
                @array![
                    (
                        cfg.independent,
                        independent_contract::Event::TwapWindowCheckpointsExceeded(
                            independent_contract::TwapWindowCheckpointsExceeded {
                                pair_id: ETH_USD_PAIR_ID,
                                aggregation_mode: AggregationMode::Median,
                                window_start_index: 0,
                                latest_checkpoint_index: cap + 1,
                                max_window_checkpoints: cap,
                            },
                        ),
                    ),
                ],
            );

        // a spot price below the reading is the candidate, as it is below the window's own TWAP
        let lower_spot: Wad = (1800 * WAD_ONE).into();
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, lower_spot);
        mock_eth_spot_and_twap(cfg, lower_spot, unread_twap);
        assert_eq!(
            common::fetch_one(adapter, cfg.eth).unwrap(),
            (lower_spot, BoundDirective::Standard),
            "wrong result below the reading",
        );
    }

    // A window at the cap is read, however many checkpoints precede its start
    #[test]
    fn test_fetch_reads_twap_of_window_at_checkpoint_cap() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let cap: u64 = independent_contract::MAX_TWAP_WINDOW_CHECKPOINTS;
        mock_window_checkpoints(cfg, ETH_USD_PAIR_ID, cap + 1, cap);
        let spot: Wad = (2000 * WAD_ONE).into();
        let twap: Wad = (1900 * WAD_ONE).into();
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, spot);
        mock_eth_spot_and_twap(cfg, spot, twap);

        let mut spy = spy_events();
        let result = common::fetch_one(IClassAdapterDispatcher { contract_address: cfg.independent }, cfg.eth);
        assert_eq!(result.unwrap(), (twap, BoundDirective::Exempt), "wrong result at the cap");
        assert_eq!(count_twap_reads_in_last_call(cfg, selector!("fetch")), 1, "window at the cap not read once");

        let events = spy.get_events().emitted_by(cfg.independent).events;
        for emitted in events.span() {
            let (_, event) = emitted;
            assert(*event.keys.at(0) != selector!("TwapWindowCheckpointsExceeded"), 'window at the cap reported');
        }
    }

    // Pragma's `calculate_twap` reverts for a window without a checkpoint after its first, which a week without
    // checkpoints for the pair leaves. Such a window is not read either: the pair's last reading stands in for
    // its TWAP under `Standard` though the venues agree, the window is reported, and the next checkpoint
    // restores the read
    #[test]
    fn test_fetch_window_without_checkpoint_takes_last_twap_reading() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };
        mock_eth_checkpoints(cfg);
        let now: u64 = get_block_timestamp();
        let spot: Wad = (2000 * WAD_ONE).into();
        let last_twap: Wad = (1900 * WAD_ONE).into();
        let unread_twap: Wad = (1800 * WAD_ONE).into();
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, spot);

        // the window's start is a second short of the latest checkpoint, which the window still holds
        start_cheat_block_timestamp_global(now + 6 * ONE_DAY - 1);
        mock_eth_spot_and_twap(cfg, spot, last_twap);
        assert_eq!(
            common::fetch_one(adapter, cfg.eth).unwrap(),
            (last_twap, BoundDirective::Exempt),
            "wrong result with a checkpoint",
        );

        start_cheat_block_timestamp_global(now + 6 * ONE_DAY);
        mock_eth_spot_and_twap(cfg, spot, unread_twap);
        let mut spy = spy_events();
        assert_eq!(
            common::fetch_one(adapter, cfg.eth).unwrap(),
            (last_twap, BoundDirective::Standard),
            "wrong result without a checkpoint",
        );
        assert_eq!(count_twap_reads_in_last_call(cfg, selector!("fetch")), 0, "window without a checkpoint read");

        spy
            .assert_emitted(
                @array![
                    (
                        cfg.independent,
                        independent_contract::Event::TwapWindowEmpty(
                            independent_contract::TwapWindowEmpty {
                                pair_id: ETH_USD_PAIR_ID,
                                aggregation_mode: AggregationMode::Median,
                                latest_checkpoint_index: 2,
                            },
                        ),
                    ),
                ],
            );

        cfg.mock_pragma.next_checkpoint(ETH_USD_PAIR_ID, get_block_timestamp());
        assert_eq!(
            common::fetch_one(adapter, cfg.eth).unwrap(),
            (unread_twap, BoundDirective::Exempt),
            "TWAP not read after a new checkpoint",
        );
    }

    // A token on `pair_id` in `aggregation_mode`, with a valid spot reading and Ekubo quotes at `spot`, and
    // Pragma's TWAP at `twap`
    fn add_asset_on_pair(
        cfg: IndependentTestConfig, pair_id: felt252, aggregation_mode: AggregationMode, spot: Wad, twap: Wad,
    ) -> ContractAddress {
        let asset: ContractAddress = common::deploy_token(
            pair_id, pair_id, 18, WAD_ONE.into(), common::ADMIN, Option::None,
        );
        cfg
            .mock_pragma
            .next_get_valid_data(
                pair_id, pragma_utils::convert_price_to_pragma_scale(spot), pragma_utils::DEFAULT_NUM_SOURCES,
            );
        cfg
            .mock_pragma
            .next_calculate_twap(pair_id, (pragma_utils::convert_price_to_pragma_scale(twap), PRAGMA_DECIMALS.into()));
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, asset, cfg.quote_tokens, spot);
        set_pair_settings(cfg, asset, PairSettings { pair_id, aggregation_mode });

        asset
    }

    // One fetch reads windows of at most `MAX_TWAP_CHECKPOINTS_PER_FETCH` checkpoints in all, pair by pair in
    // the batch's order: a window that fits what is left is read and spends it, also after a window that does
    // not fit, and a window that does not fit is left unread as a window past the cap is, and reported with
    // what was left
    #[test]
    fn test_fetch_reads_windows_within_checkpoint_budget() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let cap: u64 = independent_contract::MAX_TWAP_WINDOW_CHECKPOINTS;
        let budget: u64 = independent_contract::MAX_TWAP_CHECKPOINTS_PER_FETCH;
        let spot: Wad = (2000 * WAD_ONE).into();
        let twap: Wad = (1900 * WAD_ONE).into();
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, spot);
        mock_eth_spot_and_twap(cfg, spot, twap);
        let wbtc: ContractAddress = add_asset_on_pair(cfg, WBTC_USD_PAIR_ID, AggregationMode::Median, spot, twap);
        let pepe: ContractAddress = add_asset_on_pair(
            cfg, pragma_utils::PEPE_USD_PAIR_ID, AggregationMode::Median, spot, twap,
        );
        let test_asset: ContractAddress = add_asset_on_pair(cfg, TEST_PAIR_ID, AggregationMode::Median, spot, twap);

        // a window at the cap and one that leaves a single checkpoint of the budget, then a window that does
        // not fit that checkpoint and one that does
        mock_window_checkpoints(cfg, ETH_USD_PAIR_ID, 1, cap);
        mock_window_checkpoints(cfg, WBTC_USD_PAIR_ID, 1, budget - cap - 1);
        mock_window_checkpoints(cfg, pragma_utils::PEPE_USD_PAIR_ID, 1, 2);
        mock_window_checkpoints(cfg, TEST_PAIR_ID, 1, 1);

        let mut spy = spy_events();
        let results = common::fetch_all(
            IClassAdapterDispatcher { contract_address: cfg.independent },
            array![cfg.eth, wbtc, pepe, test_asset].span(),
        );
        assert_eq!(count_twap_reads_in_last_call(cfg, selector!("fetch")), 3, "wrong TWAP reads");

        assert_eq!((*results.at(0)).unwrap(), (twap, BoundDirective::Exempt), "wrong result at the cap");
        assert_eq!((*results.at(1)).unwrap(), (twap, BoundDirective::Exempt), "wrong result spending the budget");
        assert_eq!((*results.at(2)).unwrap(), (spot, BoundDirective::Standard), "wrong result past the budget");
        assert_eq!((*results.at(3)).unwrap(), (twap, BoundDirective::Exempt), "wrong result fitting the rest");

        spy
            .assert_emitted(
                @array![
                    (
                        cfg.independent,
                        independent_contract::Event::TwapWindowCheckpointsExceeded(
                            independent_contract::TwapWindowCheckpointsExceeded {
                                pair_id: pragma_utils::PEPE_USD_PAIR_ID,
                                aggregation_mode: AggregationMode::Median,
                                window_start_index: 0,
                                latest_checkpoint_index: 2,
                                max_window_checkpoints: 1,
                            },
                        ),
                    ),
                ],
            );
    }

    // A fetch that spends its budget on two windows at the cap leaves a third pair unread. Anyone then
    // refreshes that pair's reading in a call of its own, and the next fetch reuses every reading and reads
    // no window. A new checkpoint makes a reading stale again
    #[test]
    fn test_refresh_twap_reading_reads_pair_left_unread_by_fetch() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentAdapterDispatcher { contract_address: cfg.independent };
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };
        let cap: u64 = independent_contract::MAX_TWAP_WINDOW_CHECKPOINTS;
        let spot: Wad = (2000 * WAD_ONE).into();
        let twap: Wad = (1900 * WAD_ONE).into();
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, spot);
        mock_eth_spot_and_twap(cfg, spot, twap);
        let wbtc: ContractAddress = add_asset_on_pair(cfg, WBTC_USD_PAIR_ID, AggregationMode::Median, spot, twap);
        let pepe: ContractAddress = add_asset_on_pair(
            cfg, pragma_utils::PEPE_USD_PAIR_ID, AggregationMode::Median, spot, twap,
        );
        mock_window_checkpoints(cfg, ETH_USD_PAIR_ID, 1, cap);
        mock_window_checkpoints(cfg, WBTC_USD_PAIR_ID, 1, cap);
        mock_window_checkpoints(cfg, pragma_utils::PEPE_USD_PAIR_ID, 1, cap);
        let assets: Span<ContractAddress> = array![cfg.eth, wbtc, pepe].span();

        let results = common::fetch_all(adapter, assets);
        assert_eq!((*results.at(2)).unwrap(), (spot, BoundDirective::Standard), "pair read past the budget");
        assert(independent.is_twap_reading_current(wbtc), 'read pair not current');
        assert(!independent.is_twap_reading_current(pepe), 'unread pair current');

        cheat_caller_address(cfg.independent, common::BAD_GUY, CheatSpan::TargetCalls(1));
        independent.refresh_twap_reading(pepe);
        assert_eq!(count_twap_reads_in_last_call(cfg, selector!("refresh_twap_reading")), 1, "window not read once");
        assert(independent.is_twap_reading_current(pepe), 'refreshed pair not current');

        let results = common::fetch_all(adapter, assets);
        assert_eq!(count_twap_reads_in_last_call(cfg, selector!("fetch")), 0, "window read again");
        for result in results {
            assert_eq!((*result).unwrap(), (twap, BoundDirective::Exempt), "reading not reused");
        }

        cfg.mock_pragma.next_checkpoint(ETH_USD_PAIR_ID, get_block_timestamp());
        assert(!independent.is_twap_reading_current(cfg.eth), 'stale reading current');
    }

    // A refresh reads one window up to the cap, as a fetch does with its budget unspent: a window past the
    // cap stays unread, and is reported
    #[test]
    fn test_refresh_twap_reading_skips_window_past_checkpoint_cap() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentAdapterDispatcher { contract_address: cfg.independent };
        let cap: u64 = independent_contract::MAX_TWAP_WINDOW_CHECKPOINTS;
        mock_window_checkpoints(cfg, ETH_USD_PAIR_ID, 1, cap + 1);

        let mut spy = spy_events();
        independent.refresh_twap_reading(cfg.eth);
        assert_eq!(
            count_twap_reads_in_last_call(cfg, selector!("refresh_twap_reading")), 0, "window past the cap read",
        );
        assert(!independent.is_twap_reading_current(cfg.eth), 'unread window current');

        spy
            .assert_emitted(
                @array![
                    (
                        cfg.independent,
                        independent_contract::Event::TwapWindowCheckpointsExceeded(
                            independent_contract::TwapWindowCheckpointsExceeded {
                                pair_id: ETH_USD_PAIR_ID,
                                aggregation_mode: AggregationMode::Median,
                                window_start_index: 0,
                                latest_checkpoint_index: cap + 1,
                                max_window_checkpoints: cap,
                            },
                        ),
                    ),
                ],
            );
    }

    #[test]
    #[should_panic(expected: 'IND: Unknown asset')]
    fn test_refresh_twap_reading_unknown_asset_fail() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let unknown: ContractAddress = common::wbtc_token_deploy(Option::None);

        IIndependentAdapterDispatcher { contract_address: cfg.independent }.refresh_twap_reading(unknown);
    }

    //
    // Tests - configuration validation (ported from the retired standalone Pragma adapter)
    //

    fn set_pair_settings(cfg: IndependentTestConfig, asset: ContractAddress, settings: PairSettings) {
        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        IIndependentAdapterDispatcher { contract_address: cfg.independent }.set_pair_settings(asset, settings);
    }

    fn test_pair_settings() -> PairSettings {
        PairSettings { pair_id: TEST_PAIR_ID, ..independent_utils::eth_pair_settings() }
    }

    // A spot reading for the test pair with the given decimals
    fn mock_test_pair_spot(cfg: IndependentTestConfig, decimals: u32) {
        let response = PragmaPricesResponse {
            price: 1,
            decimals,
            last_updated_timestamp: get_block_timestamp(),
            num_sources_aggregated: pragma_utils::DEFAULT_NUM_SOURCES,
            expiration_timestamp: Option::None,
        };
        cfg.mock_pragma.next_get_data(TEST_PAIR_ID, response);
    }

    #[test]
    fn test_set_pair_settings() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentAdapterDispatcher { contract_address: cfg.independent };
        let asset: ContractAddress = common::deploy_token(
            'Asset', 'AST', 18, WAD_ONE.into(), common::ADMIN, Option::None,
        );
        let mut spy = spy_events();

        let settings = independent_utils::eth_pair_settings();
        ekubo_utils::set_uniform_wad_price(
            cfg.mock_ekubo, asset, cfg.quote_tokens, independent_utils::ETH_INIT_PRICE.into(),
        );
        set_pair_settings(cfg, asset, settings);

        assert_eq!(independent.get_pair_settings(asset), settings, "settings not stored");
        spy
            .assert_emitted(
                @array![
                    (
                        cfg.independent,
                        independent_contract::Event::PairSettingsUpdated(
                            independent_contract::PairSettingsUpdated { asset, pair_settings: settings },
                        ),
                    ),
                ],
            );
    }

    #[test]
    #[should_panic(expected: 'IND: Invalid asset address')]
    fn test_set_pair_settings_zero_asset_fail() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        set_pair_settings(cfg, Zero::zero(), independent_utils::eth_pair_settings());
    }

    // Config-time decimals check: a token past 18 decimals has no wad-scale price
    #[test]
    #[should_panic(expected: 'IND: Too many decimals')]
    fn test_set_pair_settings_too_many_decimals_fail() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let asset: ContractAddress = common::deploy_token(
            'Wide Token', 'WIDE', 19, WAD_ONE.into(), common::ADMIN, Option::None,
        );
        set_pair_settings(cfg, asset, independent_utils::eth_pair_settings());
    }

    // Pragma reports zero decimals for a pair it does not serve
    #[test]
    #[should_panic(expected: 'IND: Spot unknown pair ID')]
    fn test_set_pair_settings_spot_unknown_pair_fail() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        set_pair_settings(cfg, cfg.eth, test_pair_settings());
    }

    #[test]
    #[should_panic(expected: 'IND: Spot too many decimals')]
    fn test_set_pair_settings_spot_too_many_decimals_fail() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        mock_test_pair_spot(cfg, 19);
        set_pair_settings(cfg, cfg.eth, test_pair_settings());
    }

    #[test]
    #[should_panic(expected: 'IND: TWAP unknown pair ID')]
    fn test_set_pair_settings_twap_unknown_pair_fail() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        mock_test_pair_spot(cfg, PRAGMA_DECIMALS.into());
        set_pair_settings(cfg, cfg.eth, test_pair_settings());
    }

    #[test]
    #[should_panic(expected: 'IND: TWAP too many decimals')]
    fn test_set_pair_settings_twap_too_many_decimals_fail() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        mock_test_pair_spot(cfg, PRAGMA_DECIMALS.into());
        cfg.mock_pragma.next_calculate_twap(TEST_PAIR_ID, (1, 19));
        set_pair_settings(cfg, cfg.eth, test_pair_settings());
    }

    // Each update prices the asset's Ekubo leg through the same call, where a dead window leaves the
    // asset without its cross-check: the setter rejects a leg whose spot or TWAP window prices at zero
    #[test]
    #[should_panic(expected: 'IND: Ekubo leg unavailable')]
    fn test_set_pair_settings_dead_ekubo_spot_window_fail() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        set_ekubo_eth_prices(cfg, Zero::zero(), independent_utils::ETH_INIT_PRICE.into());
        set_pair_settings(cfg, cfg.eth, independent_utils::eth_pair_settings());
    }

    #[test]
    #[should_panic(expected: 'IND: Ekubo leg unavailable')]
    fn test_set_pair_settings_dead_ekubo_twap_window_fail() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        set_ekubo_eth_prices(cfg, independent_utils::ETH_INIT_PRICE.into(), Zero::zero());
        set_pair_settings(cfg, cfg.eth, independent_utils::eth_pair_settings());
    }

    #[test]
    fn test_set_ekubo_oracle() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentAdapterDispatcher { contract_address: cfg.independent };
        let mut spy = spy_events();

        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        independent.set_ekubo_oracle(common::NON_ZERO_ADDR);

        assert_eq!(independent.get_ekubo_oracle(), common::NON_ZERO_ADDR, "ekubo oracle not set");
        spy
            .assert_emitted(
                @array![
                    (
                        cfg.independent,
                        independent_contract::Event::EkuboOracleUpdated(
                            independent_contract::EkuboOracleUpdated { old: cfg.ekubo, new: common::NON_ZERO_ADDR },
                        ),
                    ),
                ],
            );
    }

    #[test]
    #[should_panic(expected: 'IND: Zero ekubo oracle')]
    fn test_set_ekubo_oracle_zero_fail() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        IIndependentAdapterDispatcher { contract_address: cfg.independent }.set_ekubo_oracle(Zero::zero());
    }

    // epsilon at both inclusive bounds is accepted
    #[test]
    fn test_set_epsilon_boundary_pass() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentAdapterDispatcher { contract_address: cfg.independent };
        let mut spy = spy_events();

        let lower: wadray::Ray = independent_contract::EPSILON_LOWER_BOUND.into();
        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        independent.set_epsilon(lower);
        assert_eq!(independent.get_epsilon(), lower, "wrong lower boundary");

        let upper: wadray::Ray = independent_contract::EPSILON_UPPER_BOUND.into();
        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        independent.set_epsilon(upper);
        assert_eq!(independent.get_epsilon(), upper, "wrong upper boundary");

        spy
            .assert_emitted(
                @array![
                    (
                        cfg.independent,
                        independent_contract::Event::EpsilonUpdated(
                            independent_contract::EpsilonUpdated { epsilon: lower },
                        ),
                    ),
                    (
                        cfg.independent,
                        independent_contract::Event::EpsilonUpdated(
                            independent_contract::EpsilonUpdated { epsilon: upper },
                        ),
                    ),
                ],
            );
    }

    #[test]
    #[should_panic(expected: 'IND: Invalid pair ID')]
    fn test_set_pair_settings_invalid_pair_id_fail() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentAdapterDispatcher { contract_address: cfg.independent };

        let mut settings = independent_utils::eth_pair_settings();
        settings.pair_id = 0;
        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        independent.set_pair_settings(cfg.eth, settings);
    }

    #[test]
    #[should_panic(expected: 'IND: Epsilon out of bounds')]
    fn test_set_epsilon_too_low_fail() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentAdapterDispatcher { contract_address: cfg.independent };

        let epsilon: wadray::Ray = (independent_contract::EPSILON_LOWER_BOUND - 1).into();
        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        independent.set_epsilon(epsilon);
    }

    #[test]
    #[should_panic(expected: 'IND: Epsilon out of bounds')]
    fn test_set_epsilon_too_high_fail() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentAdapterDispatcher { contract_address: cfg.independent };

        let epsilon: wadray::Ray = (independent_contract::EPSILON_UPPER_BOUND + 1).into();
        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        independent.set_epsilon(epsilon);
    }

    #[test]
    fn test_set_price_validity_thresholds_pass() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentAdapterDispatcher { contract_address: cfg.independent };
        let mut spy = spy_events();

        let new_thresholds = PriceValidityThresholds { freshness: 5 * 60, sources: 8 };
        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        independent.set_price_validity_thresholds(new_thresholds.freshness, new_thresholds.sources);
        assert_eq!(independent.get_price_validity_thresholds(), new_thresholds, "wrong thresholds");

        spy
            .assert_emitted(
                @array![
                    (
                        cfg.independent,
                        independent_contract::Event::PriceValidityThresholdsUpdated(
                            independent_contract::PriceValidityThresholdsUpdated {
                                old_thresholds: PriceValidityThresholds {
                                    freshness: independent_utils::FRESHNESS, sources: pragma_utils::SOURCES_THRESHOLD,
                                },
                                new_thresholds,
                            },
                        ),
                    ),
                ],
            );
    }

    // thresholds at both inclusive bounds are accepted
    #[test]
    fn test_set_price_validity_thresholds_boundary_pass() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentAdapterDispatcher { contract_address: cfg.independent };

        let lower = PriceValidityThresholds {
            freshness: independent_contract::FRESHNESS_LOWER_BOUND, sources: independent_contract::SOURCES_LOWER_BOUND,
        };
        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        independent.set_price_validity_thresholds(lower.freshness, lower.sources);
        assert_eq!(independent.get_price_validity_thresholds(), lower, "wrong lower boundary");

        let upper = PriceValidityThresholds {
            freshness: independent_contract::FRESHNESS_UPPER_BOUND, sources: independent_contract::SOURCES_UPPER_BOUND,
        };
        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        independent.set_price_validity_thresholds(upper.freshness, upper.sources);
        assert_eq!(independent.get_price_validity_thresholds(), upper, "wrong upper boundary");
    }

    #[test]
    #[should_panic(expected: 'IND: Freshness out of bounds')]
    fn test_set_price_validity_thresholds_freshness_too_low_fail() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentAdapterDispatcher { contract_address: cfg.independent };

        let invalid_freshness: u64 = independent_contract::FRESHNESS_LOWER_BOUND - 1;
        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        independent.set_price_validity_thresholds(invalid_freshness, pragma_utils::SOURCES_THRESHOLD);
    }

    #[test]
    #[should_panic(expected: 'IND: Freshness out of bounds')]
    fn test_set_price_validity_thresholds_freshness_too_high_fail() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentAdapterDispatcher { contract_address: cfg.independent };

        let invalid_freshness: u64 = independent_contract::FRESHNESS_UPPER_BOUND + 1;
        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        independent.set_price_validity_thresholds(invalid_freshness, pragma_utils::SOURCES_THRESHOLD);
    }

    #[test]
    #[should_panic(expected: 'IND: Sources out of bounds')]
    fn test_set_price_validity_thresholds_sources_too_low_fail() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentAdapterDispatcher { contract_address: cfg.independent };

        let invalid_sources: u32 = independent_contract::SOURCES_LOWER_BOUND - 1;
        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        independent.set_price_validity_thresholds(independent_utils::FRESHNESS, invalid_sources);
    }

    #[test]
    #[should_panic(expected: 'IND: Sources out of bounds')]
    fn test_set_price_validity_thresholds_sources_too_high_fail() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentAdapterDispatcher { contract_address: cfg.independent };

        let invalid_sources: u32 = independent_contract::SOURCES_UPPER_BOUND + 1;
        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        independent.set_price_validity_thresholds(independent_utils::FRESHNESS, invalid_sources);
    }

    // A reading timestamped in the future (publisher/sequencer clock skew) stays valid as
    // long as it has enough sources: validity falls back to the source count alone
    #[test]
    fn test_fetch_future_timestamp_still_valid() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.independent };

        let pragma_price: Wad = (2000 * WAD_ONE).into();
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, cfg.eth, pragma_price, get_block_timestamp() + 1000);
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, pragma_price);

        let (price, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(price, pragma_price, "wrong price");
        assert_eq!(directive, BoundDirective::Exempt, "wrong directive");
    }
}
