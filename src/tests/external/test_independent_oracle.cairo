mod test_independent_oracle {
    use access_control::{IAccessControlDispatcher, IAccessControlDispatcherTrait};
    use opus::constants::{ETH_USD_PAIR_ID, PRAGMA_DECIMALS};
    use opus::external::independent_oracle::{
        IIndependentOracleDispatcher, IIndependentOracleDispatcherTrait, independent_oracle as independent_contract,
    };
    use opus::external::roles::independent_oracle_roles;
    use opus::interfaces::IClassOracle::{IClassOracleDispatcher, IClassOracleDispatcherTrait};
    use opus::mock::mock_pragma::IMockPragmaDispatcherTrait;
    use opus::tests::common;
    use opus::tests::external::utils::independent_utils::IndependentTestConfig;
    use opus::tests::external::utils::{ekubo_utils, independent_utils, pragma_utils};
    use opus::types::Directive;
    use snforge_std::{
        CheatSpan, EventSpyAssertionsTrait, cheat_caller_address, spy_events, start_cheat_block_timestamp_global,
    };
    use starknet::get_block_timestamp;
    use wadray::{WAD_ONE, Wad};

    //
    // Tests - Deployment and setters
    //

    #[test]
    fn test_independent_setup() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentOracleDispatcher { contract_address: cfg.independent };
        let class = IClassOracleDispatcher { contract_address: cfg.independent };

        let independent_ac = IAccessControlDispatcher { contract_address: cfg.independent };
        assert(independent_ac.get_admin() == independent_utils::IND_ADMIN, 'wrong admin');
        assert(
            independent_ac.get_roles(independent_utils::IND_ADMIN) == independent_oracle_roles::ADMIN,
            'wrong admin role',
        );

        assert(class.get_name() == 'Independent', 'wrong name');
        assert(independent.get_freshness() == independent_utils::FRESHNESS, 'wrong freshness');
        assert(independent.get_ekubo_oracle() == cfg.ekubo, 'wrong ekubo oracle');

        let (pair_settings, epsilon, stale_budget) = independent.get_asset_config(cfg.eth);
        assert(pair_settings.pair_id == ETH_USD_PAIR_ID, 'wrong pair id');
        assert(pair_settings.sources == pragma_utils::SOURCES_THRESHOLD, 'wrong sources');
        assert(epsilon == independent_utils::EPSILON.into(), 'wrong epsilon');
        assert(stale_budget == independent_utils::STALE_BUDGET, 'wrong stale budget');
    }

    #[test]
    #[should_panic(expected: 'Caller missing role')]
    fn test_set_asset_config_unauthorized() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentOracleDispatcher { contract_address: cfg.independent };

        cheat_caller_address(cfg.independent, common::BAD_GUY, CheatSpan::TargetCalls(1));
        independent
            .set_asset_config(
                cfg.eth,
                independent_utils::eth_pair_settings(),
                independent_utils::EPSILON.into(),
                independent_utils::STALE_BUDGET,
            );
    }

    #[test]
    #[should_panic(expected: 'Caller missing role')]
    fn test_set_freshness_unauthorized() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentOracleDispatcher { contract_address: cfg.independent };

        cheat_caller_address(cfg.independent, common::BAD_GUY, CheatSpan::TargetCalls(1));
        independent.set_freshness(independent_utils::FRESHNESS);
    }

    #[test]
    #[should_panic(expected: 'Caller missing role')]
    fn test_set_ekubo_oracle_unauthorized() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentOracleDispatcher { contract_address: cfg.independent };

        cheat_caller_address(cfg.independent, common::BAD_GUY, CheatSpan::TargetCalls(1));
        independent.set_ekubo_oracle(cfg.ekubo);
    }

    //
    // Tests - fetch
    //

    // Valid Pragma + Ekubo within epsilon: candidate is the Pragma price, exempt from the guard
    #[test]
    fn test_fetch_agreement_exempt() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let class = IClassOracleDispatcher { contract_address: cfg.independent };

        let pragma_price: Wad = (2000 * WAD_ONE).into();
        // 2% above Pragma, within the 4% epsilon
        let ekubo_price: Wad = (2040 * WAD_ONE).into();
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, cfg.eth, pragma_price, get_block_timestamp());
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, ekubo_price);

        let mut spy = spy_events();

        let (price, directive) = class.fetch(cfg.eth).unwrap();
        assert_eq!(price, pragma_price, "wrong price");
        assert(directive == Directive::Exempt, 'wrong directive');

        spy
            .assert_emitted(
                @array![
                    (
                        cfg.independent,
                        independent_contract::Event::AgreementOverride(
                            independent_contract::AgreementOverride {
                                asset: cfg.eth, pragma: pragma_price, ekubo: ekubo_price,
                            },
                        ),
                    ),
                ],
            );
    }

    // Valid Pragma + Ekubo beyond epsilon: the candidate is ALWAYS Pragma's pessimistic
    // min(spot, 7d TWAP) — never the Ekubo value
    #[test]
    fn test_fetch_dissent_candidate_is_pragma_min() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let class = IClassOracleDispatcher { contract_address: cfg.independent };

        let spot_price: Wad = (2000 * WAD_ONE).into();
        let twap_price: Wad = (1900 * WAD_ONE).into();
        let ekubo_price: Wad = (3000 * WAD_ONE).into();
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, cfg.eth, spot_price, get_block_timestamp());
        // overwrite the TWAP leg so that it is the lower of the two Pragma legs
        cfg
            .mock_pragma
            .next_calculate_twap(
                ETH_USD_PAIR_ID, (pragma_utils::convert_price_to_pragma_scale(twap_price), PRAGMA_DECIMALS.into()),
            );
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, ekubo_price);

        let mut spy = spy_events();

        let (price, directive) = class.fetch(cfg.eth).unwrap();
        // min(spot, twap) proves both the min and that the source is Pragma, not Ekubo
        assert_eq!(price, twap_price, "candidate should be pragma min");
        assert(directive == Directive::BoundDissent, 'wrong directive');

        let agreement_override = independent_contract::Event::AgreementOverride(
            independent_contract::AgreementOverride { asset: cfg.eth, pragma: twap_price, ekubo: ekubo_price },
        );
        spy.assert_not_emitted(@array![(cfg.independent, agreement_override)]);
    }

    // Invalid Pragma (too few sources) + fresh reading + Ekubo within epsilon of the invalid
    // spot: Ekubo prices, witness testifies without veto
    #[test]
    fn test_fetch_invalid_fresh_witness_dissent() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let class = IClassOracleDispatcher { contract_address: cfg.independent };

        let spot_price: Wad = (2000 * WAD_ONE).into();
        // within the 4% epsilon of the invalid spot
        let ekubo_price: Wad = (2040 * WAD_ONE).into();
        independent_utils::mock_invalid_sources_update(cfg.mock_pragma, spot_price, get_block_timestamp());
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, ekubo_price);

        let mut spy = spy_events();

        let (price, directive) = class.fetch(cfg.eth).unwrap();
        assert_eq!(price, ekubo_price, "wrong price");
        assert(directive == Directive::BoundDissent, 'wrong directive');

        spy
            .assert_emitted(
                @array![
                    (
                        cfg.independent,
                        independent_contract::Event::WitnessStale(
                            independent_contract::WitnessStale { asset: cfg.eth, age: 0, vetoed: false },
                        ),
                    ),
                ],
            );
    }

    // Invalid Pragma + Ekubo deviating beyond epsilon from the invalid spot: the stale
    // witness vetoes upward movement
    #[test]
    fn test_fetch_invalid_fresh_witness_veto() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let class = IClassOracleDispatcher { contract_address: cfg.independent };

        let spot_price: Wad = (2000 * WAD_ONE).into();
        // 25% above the invalid spot, far beyond the 4% epsilon
        let ekubo_price: Wad = (2500 * WAD_ONE).into();
        independent_utils::mock_invalid_sources_update(cfg.mock_pragma, spot_price, get_block_timestamp());
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, ekubo_price);

        let mut spy = spy_events();

        let (price, directive) = class.fetch(cfg.eth).unwrap();
        assert_eq!(price, ekubo_price, "wrong price");
        assert(directive == Directive::BoundDegraded, 'wrong directive');

        spy
            .assert_emitted(
                @array![
                    (
                        cfg.independent,
                        independent_contract::Event::WitnessStale(
                            independent_contract::WitnessStale { asset: cfg.eth, age: 0, vetoed: true },
                        ),
                    ),
                ],
            );
    }

    // Invalid Pragma with a reading older than the stale budget: the witness is too old to
    // testify, so even a wildly deviating Ekubo price is only dissent, not a veto
    #[test]
    fn test_fetch_invalid_stale_witness_too_old() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let class = IClassOracleDispatcher { contract_address: cfg.independent };

        let spot_price: Wad = (2000 * WAD_ONE).into();
        let ekubo_price: Wad = (2500 * WAD_ONE).into();
        let update_ts: u64 = get_block_timestamp();
        // valid sources, but staleness alone invalidates the reading after the warp
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, cfg.eth, spot_price, update_ts);
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, ekubo_price);

        let age: u64 = independent_utils::STALE_BUDGET + 60;
        start_cheat_block_timestamp_global(update_ts + age);

        let mut spy = spy_events();

        let (price, directive) = class.fetch(cfg.eth).unwrap();
        assert_eq!(price, ekubo_price, "wrong price");
        assert(directive == Directive::BoundDissent, 'wrong directive');

        spy
            .assert_emitted(
                @array![
                    (
                        cfg.independent,
                        independent_contract::Event::WitnessStale(
                            independent_contract::WitnessStale { asset: cfg.eth, age, vetoed: false },
                        ),
                    ),
                ],
            );
    }

    // Invalid Pragma + all Ekubo legs zero: no usable price at all
    #[test]
    fn test_fetch_no_usable_price() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let class = IClassOracleDispatcher { contract_address: cfg.independent };

        independent_utils::mock_invalid_sources_update(cfg.mock_pragma, (2000 * WAD_ONE).into(), get_block_timestamp());

        let result = class.fetch(cfg.eth);
        assert(result.is_err(), 'fetch should fail');
        assert(result.unwrap_err() == 'IND: No usable price', 'wrong err');
    }

    // NSTR regression: a sub-floor (too few sources) reading with the pool nudged within
    // epsilon of the spot must NEVER produce an agreement exemption
    #[test]
    fn test_fetch_sub_floor_sources_never_exempt() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let class = IClassOracleDispatcher { contract_address: cfg.independent };

        let spot_price: Wad = (2000 * WAD_ONE).into();
        // nudged to within 0.5% of the invalid spot
        let ekubo_price: Wad = (2010 * WAD_ONE).into();
        independent_utils::mock_invalid_sources_update(cfg.mock_pragma, spot_price, get_block_timestamp());
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, ekubo_price);

        let mut spy = spy_events();

        let (price, directive) = class.fetch(cfg.eth).unwrap();
        assert_eq!(price, ekubo_price, "wrong price");
        assert(directive != Directive::Exempt, 'must never be exempt');
        assert(directive == Directive::BoundDissent, 'wrong directive');

        let agreement_override = independent_contract::Event::AgreementOverride(
            independent_contract::AgreementOverride { asset: cfg.eth, pragma: spot_price, ekubo: ekubo_price },
        );
        spy.assert_not_emitted(@array![(cfg.independent, agreement_override)]);
    }

    #[test]
    fn test_fetch_unknown_asset() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let class = IClassOracleDispatcher { contract_address: cfg.independent };

        let unknown = common::wbtc_token_deploy(Option::None);

        let result = class.fetch(unknown);
        assert(result.is_err(), 'fetch should fail');
        assert(result.unwrap_err() == 'IND: Unknown asset', 'wrong err');
    }

    //
    // Tests - configuration validation (ported from the retired standalone Pragma adapter)
    //

    fn config_with(sources: u32) -> opus::types::pragma::PairSettings {
        let mut settings = independent_utils::eth_pair_settings();
        settings.sources = sources;
        settings
    }

    #[test]
    #[should_panic(expected: 'IND: Invalid pair ID')]
    fn test_set_asset_config_invalid_pair_id_fail() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentOracleDispatcher { contract_address: cfg.independent };

        let mut settings = independent_utils::eth_pair_settings();
        settings.pair_id = 0;
        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        independent
            .set_asset_config(cfg.eth, settings, independent_utils::EPSILON.into(), independent_utils::STALE_BUDGET);
    }

    #[test]
    #[should_panic(expected: 'IND: Sources out of bounds')]
    fn test_set_asset_config_sources_too_low_fail() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentOracleDispatcher { contract_address: cfg.independent };

        let settings = config_with(independent_contract::SOURCES_LOWER_BOUND - 1);
        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        independent
            .set_asset_config(cfg.eth, settings, independent_utils::EPSILON.into(), independent_utils::STALE_BUDGET);
    }

    #[test]
    #[should_panic(expected: 'IND: Sources out of bounds')]
    fn test_set_asset_config_sources_too_high_fail() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentOracleDispatcher { contract_address: cfg.independent };

        let settings = config_with(independent_contract::SOURCES_UPPER_BOUND + 1);
        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        independent
            .set_asset_config(cfg.eth, settings, independent_utils::EPSILON.into(), independent_utils::STALE_BUDGET);
    }

    // sources at both inclusive bounds are accepted
    #[test]
    fn test_set_asset_config_sources_boundary_pass() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentOracleDispatcher { contract_address: cfg.independent };

        let settings = config_with(independent_contract::SOURCES_LOWER_BOUND);
        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        independent
            .set_asset_config(cfg.eth, settings, independent_utils::EPSILON.into(), independent_utils::STALE_BUDGET);
        let (stored, _, _) = independent.get_asset_config(cfg.eth);
        assert(stored.sources == independent_contract::SOURCES_LOWER_BOUND, 'wrong lower boundary');

        let settings = config_with(independent_contract::SOURCES_UPPER_BOUND);
        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        independent
            .set_asset_config(cfg.eth, settings, independent_utils::EPSILON.into(), independent_utils::STALE_BUDGET);
        let (stored, _, _) = independent.get_asset_config(cfg.eth);
        assert(stored.sources == independent_contract::SOURCES_UPPER_BOUND, 'wrong upper boundary');
    }

    #[test]
    #[should_panic(expected: 'IND: Epsilon out of bounds')]
    fn test_set_asset_config_epsilon_too_low_fail() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentOracleDispatcher { contract_address: cfg.independent };

        let epsilon: wadray::Ray = (independent_contract::EPSILON_LOWER_BOUND - 1).into();
        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        independent
            .set_asset_config(
                cfg.eth, independent_utils::eth_pair_settings(), epsilon, independent_utils::STALE_BUDGET,
            );
    }

    #[test]
    #[should_panic(expected: 'IND: Epsilon out of bounds')]
    fn test_set_asset_config_epsilon_too_high_fail() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentOracleDispatcher { contract_address: cfg.independent };

        let epsilon: wadray::Ray = (independent_contract::EPSILON_UPPER_BOUND + 1).into();
        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        independent
            .set_asset_config(
                cfg.eth, independent_utils::eth_pair_settings(), epsilon, independent_utils::STALE_BUDGET,
            );
    }

    #[test]
    #[should_panic(expected: 'IND: Budget out of bounds')]
    fn test_set_asset_config_budget_too_low_fail() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentOracleDispatcher { contract_address: cfg.independent };

        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        independent
            .set_asset_config(
                cfg.eth,
                independent_utils::eth_pair_settings(),
                independent_utils::EPSILON.into(),
                independent_contract::STALE_BUDGET_LOWER_BOUND - 1,
            );
    }

    #[test]
    #[should_panic(expected: 'IND: Budget out of bounds')]
    fn test_set_asset_config_budget_too_high_fail() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentOracleDispatcher { contract_address: cfg.independent };

        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        independent
            .set_asset_config(
                cfg.eth,
                independent_utils::eth_pair_settings(),
                independent_utils::EPSILON.into(),
                independent_contract::STALE_BUDGET_UPPER_BOUND + 1,
            );
    }

    #[test]
    fn test_set_freshness_pass() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentOracleDispatcher { contract_address: cfg.independent };

        let new_freshness: u64 = 5 * 60;
        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        independent.set_freshness(new_freshness);
        assert(independent.get_freshness() == new_freshness, 'wrong freshness');
    }

    #[test]
    #[should_panic(expected: 'IND: Freshness out of bounds')]
    fn test_set_freshness_too_low_fail() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentOracleDispatcher { contract_address: cfg.independent };

        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        independent.set_freshness(independent_contract::FRESHNESS_LOWER_BOUND - 1);
    }

    #[test]
    #[should_panic(expected: 'IND: Freshness out of bounds')]
    fn test_set_freshness_too_high_fail() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let independent = IIndependentOracleDispatcher { contract_address: cfg.independent };

        cheat_caller_address(cfg.independent, independent_utils::IND_ADMIN, CheatSpan::TargetCalls(1));
        independent.set_freshness(independent_contract::FRESHNESS_UPPER_BOUND + 1);
    }

    // A reading timestamped in the future (publisher/sequencer clock skew) stays valid as
    // long as it has enough sources: validity falls back to the source count alone
    #[test]
    fn test_fetch_future_timestamp_still_valid() {
        let cfg: IndependentTestConfig = independent_utils::independent_deploy();
        let class = IClassOracleDispatcher { contract_address: cfg.independent };

        let pragma_price: Wad = (2000 * WAD_ONE).into();
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, cfg.eth, pragma_price, get_block_timestamp() + 1000);
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, pragma_price);

        let (price, directive) = class.fetch(cfg.eth).unwrap();
        assert_eq!(price, pragma_price, "wrong price");
        assert(directive == Directive::Exempt, 'wrong directive');
    }
}
