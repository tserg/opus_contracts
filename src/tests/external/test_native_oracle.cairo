mod test_native_oracle {
    use access_control::{IAccessControlDispatcher, IAccessControlDispatcherTrait};
    use core::num::traits::Zero;
    use opus::external::native_oracle::native_oracle::OBS_PERIOD;
    use opus::external::native_oracle::{
        INativeOracleDispatcher, INativeOracleDispatcherTrait, native_oracle as native_contract,
    };
    use opus::external::roles::native_oracle_roles;
    use opus::interfaces::IClassOracle::{IClassOracleDispatcher, IClassOracleDispatcherTrait};
    use opus::mock::mock_ekubo_core::IMockEkuboCoreDispatcherTrait;
    use opus::tests::external::utils::native_utils::NativeTestConfig;
    use opus::tests::external::utils::{ekubo_utils, native_utils};
    use opus::types::ekubo::PoolKey;
    use opus::types::{BoundDirective, LivenessState};
    use opus::utils::ekubo_oracle_adapter::ekubo_oracle_adapter_component::SPOT_TWAP_DURATION;
    use snforge_std::{EventSpyAssertionsTrait, spy_events, start_cheat_block_timestamp_global};
    use starknet::get_block_timestamp;
    use wadray::WAD_ONE;

    //
    // Tests - Deployment and setters
    //

    #[test]
    fn test_native_setup() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let native = INativeOracleDispatcher { contract_address: cfg.native };
        let class = IClassOracleDispatcher { contract_address: cfg.native };

        let native_ac = IAccessControlDispatcher { contract_address: cfg.native };
        assert(native_ac.get_admin() == native_utils::NAT_ADMIN, 'wrong admin');
        assert(native_ac.get_roles(native_utils::NAT_ADMIN) == native_oracle_roles::ADMIN, 'wrong admin role');

        assert(class.get_name() == 'Native', 'wrong name');
        assert(native.get_oracle_token() == cfg.oracle_token, 'wrong oracle token');

        let pool: PoolKey = native_utils::setup_eth(cfg);
        assert(native.get_reference_pool(cfg.eth) == pool, 'wrong reference pool');
    }

    // Distinctness invariant: the reference pool must not be drawn on by the oracle extension
    #[test]
    #[should_panic(expected: 'NAT: Pool is oracle pool')]
    fn test_set_reference_pool_oracle_extension_fail() {
        let cfg: NativeTestConfig = native_utils::native_deploy();

        let pool = PoolKey {
            token0: cfg.eth,
            token1: cfg.ref_quote,
            fee: 0,
            tick_spacing: native_utils::TICK_SPACING,
            extension: cfg.mock_ekubo.contract_address,
        };
        native_utils::set_reference_pool(cfg, cfg.eth, pool);
    }

    // The oracle token needs no reference-pool config: its quote pools are the venues
    #[test]
    #[should_panic(expected: 'NAT: Oracle token')]
    fn test_set_reference_pool_oracle_token_fail() {
        let cfg: NativeTestConfig = native_utils::native_deploy();

        let pool = PoolKey {
            token0: cfg.oracle_token,
            token1: cfg.ref_quote,
            fee: 0,
            tick_spacing: native_utils::TICK_SPACING,
            extension: native_utils::REF_EXTENSION,
        };
        native_utils::set_reference_pool(cfg, cfg.oracle_token, pool);
    }

    // Loop safety: an unconfigured non-oracle asset errors instead of panicking
    #[test]
    fn test_fetch_unknown_asset() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let class = IClassOracleDispatcher { contract_address: cfg.native };

        let result = class.fetch(cfg.eth);
        assert(result.is_err(), 'fetch should fail');
        assert(result.unwrap_err() == 'NAT: Unknown asset', 'wrong err');
    }

    //
    // Tests - liveness
    //

    // Just-in-time liquidity: add liquidity, observe, remove — the next gated observation
    // zeroes the counter
    #[test]
    fn test_jit_liveness() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let native = INativeOracleDispatcher { contract_address: cfg.native };
        let class = IClassOracleDispatcher { contract_address: cfg.native };

        let pool: PoolKey = native_utils::setup_eth(cfg);
        let start_ts: u64 = get_block_timestamp();

        let (price, directive) = class.fetch(cfg.eth).unwrap();
        assert_eq!(price, native_utils::ETH_PRICE.into(), "wrong price");
        assert(directive == BoundDirective::UpFrozen, 'wrong directive #1');

        let state: LivenessState = native.get_liveness(cfg.eth);
        assert(state.consecutive_live == 1, 'wrong live count #1');
        assert(state.last_obs_ts == start_ts, 'wrong obs ts #1');

        // liquidity vanishes; the next gated observation catches it
        cfg.mock_core.set_pool_liquidity(pool, 0);
        start_cheat_block_timestamp_global(start_ts + OBS_PERIOD);

        let mut spy = spy_events();

        let (_, directive) = class.fetch(cfg.eth).unwrap();
        assert(directive == BoundDirective::UpFrozen, 'wrong directive #2');

        let state: LivenessState = native.get_liveness(cfg.eth);
        assert(state.consecutive_live == 0, 'wrong live count #2');
        assert(state.last_obs_ts == start_ts + OBS_PERIOD, 'wrong obs ts #2');

        spy
            .assert_emitted(
                @array![
                    (
                        cfg.native,
                        native_contract::Event::LivenessBreached(
                            native_contract::LivenessBreached { asset: cfg.eth, pool },
                        ),
                    ),
                ],
            );
    }

    // Fail-safe bootstrap: a freshly configured asset starts degraded and needs
    // REQUIRED_LIVE_OBS consecutive live gated observations before confirmation
    #[test]
    fn test_bootstrap_requires_sustained_liveness() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let class = IClassOracleDispatcher { contract_address: cfg.native };

        native_utils::setup_eth(cfg);

        let mut spy = spy_events();

        let (_, directive) = class.fetch(cfg.eth).unwrap();
        assert(directive == BoundDirective::UpFrozen, 'wrong directive #1');
        spy
            .assert_emitted(
                @array![
                    (
                        cfg.native,
                        native_contract::Event::DegradedModeEntered(
                            native_contract::DegradedModeEntered { asset: cfg.eth },
                        ),
                    ),
                ],
            );

        // observations 2 and 3 are still short of REQUIRED_LIVE_OBS = 4
        start_cheat_block_timestamp_global(get_block_timestamp() + OBS_PERIOD);
        let (_, directive) = class.fetch(cfg.eth).unwrap();
        assert(directive == BoundDirective::UpFrozen, 'wrong directive #2');

        start_cheat_block_timestamp_global(get_block_timestamp() + OBS_PERIOD);
        let (_, directive) = class.fetch(cfg.eth).unwrap();
        assert(directive == BoundDirective::UpFrozen, 'wrong directive #3');

        // the 4th consecutive live gated observation confirms
        start_cheat_block_timestamp_global(get_block_timestamp() + OBS_PERIOD);
        let (price, directive) = class.fetch(cfg.eth).unwrap();
        assert_eq!(price, native_utils::ETH_PRICE.into(), "wrong price");
        assert(directive == BoundDirective::DownDoubling, 'wrong directive #4');
        spy
            .assert_emitted(
                @array![
                    (
                        cfg.native,
                        native_contract::Event::DegradedModeExited(
                            native_contract::DegradedModeExited { asset: cfg.eth },
                        ),
                    ),
                ],
            );
    }

    // Time gate: two fetches within one OBS_PERIOD record a single observation
    #[test]
    fn test_observation_time_gate() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let native = INativeOracleDispatcher { contract_address: cfg.native };
        let class = IClassOracleDispatcher { contract_address: cfg.native };

        native_utils::setup_eth(cfg);
        let start_ts: u64 = get_block_timestamp();

        class.fetch(cfg.eth).unwrap();

        start_cheat_block_timestamp_global(start_ts + OBS_PERIOD - 1);
        class.fetch(cfg.eth).unwrap();

        let state: LivenessState = native.get_liveness(cfg.eth);
        assert(state.consecutive_live == 1, 'second obs within period');
        assert(state.last_obs_ts == start_ts, 'obs ts should not move');
    }

    //
    // Tests - agreement
    //

    // Single-divergence degrade (no strike state): the same fetch that detects the deviation
    // emits ReferenceDiverged and returns UpFrozen; restoring agreement exits
    #[test]
    fn test_reference_divergence_and_recovery() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let class = IClassOracleDispatcher { contract_address: cfg.native };

        native_utils::setup_eth(cfg);

        let (_, directive) = native_utils::gated_fetches(cfg, cfg.eth, 4).unwrap();
        assert(directive == BoundDirective::DownDoubling, 'setup not confirmed');

        // extension spot leg moves 5% off the reference pool spot (1 wad), beyond DELTA_POOL (3%)
        ekubo_utils::set_pair_wad_price_for_period(
            cfg.mock_ekubo, cfg.eth, cfg.ref_quote, SPOT_TWAP_DURATION, (WAD_ONE + WAD_ONE / 20).into(),
        );

        let mut spy = spy_events();

        let (_, directive) = class.fetch(cfg.eth).unwrap();
        assert(directive == BoundDirective::UpFrozen, 'should degrade on divergence');

        spy
            .assert_emitted(
                @array![
                    (
                        cfg.native,
                        native_contract::Event::ReferenceDiverged(
                            native_contract::ReferenceDiverged { asset: cfg.eth, deviation: (WAD_ONE / 20).into() },
                        ),
                    ),
                    (
                        cfg.native,
                        native_contract::Event::DegradedModeEntered(
                            native_contract::DegradedModeEntered { asset: cfg.eth },
                        ),
                    ),
                ],
            );

        // restore agreement: the next fetch exits degraded mode
        ekubo_utils::set_pair_wad_price_for_period(
            cfg.mock_ekubo, cfg.eth, cfg.ref_quote, SPOT_TWAP_DURATION, native_utils::REF_PRICE.into(),
        );

        let mut spy = spy_events();

        let (_, directive) = class.fetch(cfg.eth).unwrap();
        assert(directive == BoundDirective::DownDoubling, 'should recover');

        spy
            .assert_emitted(
                @array![
                    (
                        cfg.native,
                        native_contract::Event::DegradedModeExited(
                            native_contract::DegradedModeExited { asset: cfg.eth },
                        ),
                    ),
                ],
            );
    }

    // Token1 orientation: with the asset as token1 and sqrt_ratio = 2^128 at equal decimals,
    // the inverted reference spot is exactly 1 wad — proven by the 3% agreement boundary
    #[test]
    fn test_token1_orientation() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let class = IClassOracleDispatcher { contract_address: cfg.native };

        // asset deliberately as token1
        let pool = PoolKey {
            token0: cfg.ref_quote,
            token1: cfg.eth,
            fee: 0,
            tick_spacing: native_utils::TICK_SPACING,
            extension: native_utils::REF_EXTENSION,
        };
        native_utils::set_reference_pool(cfg, cfg.eth, pool);
        cfg.mock_core.set_pool_liquidity(pool, native_utils::REF_POOL_LIQUIDITY);
        cfg.mock_core.set_pool_price(pool, ekubo_utils::TWO_POW_128);
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, native_utils::ETH_PRICE.into());
        // the agreement leg quotes the asset in the pool's other token (token0)
        ekubo_utils::set_pair_wad_price_for_period(
            cfg.mock_ekubo, cfg.eth, cfg.ref_quote, SPOT_TWAP_DURATION, WAD_ONE.into(),
        );

        let (_, directive) = native_utils::gated_fetches(cfg, cfg.eth, 4).unwrap();
        assert(directive == BoundDirective::DownDoubling, 'wrong directive #1');

        // exactly at the 3% tolerance of a 1-wad reference: not exceeded
        ekubo_utils::set_pair_wad_price_for_period(
            cfg.mock_ekubo, cfg.eth, cfg.ref_quote, SPOT_TWAP_DURATION, (WAD_ONE + 3 * WAD_ONE / 100).into(),
        );
        let (_, directive) = class.fetch(cfg.eth).unwrap();
        assert(directive == BoundDirective::DownDoubling, 'boundary should agree');

        // 5% off: exceeded
        ekubo_utils::set_pair_wad_price_for_period(
            cfg.mock_ekubo, cfg.eth, cfg.ref_quote, SPOT_TWAP_DURATION, (WAD_ONE + WAD_ONE / 20).into(),
        );
        let (_, directive) = class.fetch(cfg.eth).unwrap();
        assert(directive == BoundDirective::UpFrozen, 'should degrade');
    }

    //
    // Tests - oracle token (zero per-asset config)
    //

    // The oracle token prices without any reference-pool config; liveness runs over its
    // canonical quote pools with MIN_LIVE_ORACLE_POOLS = 2
    #[test]
    fn test_oracle_token_liveness() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let native = INativeOracleDispatcher { contract_address: cfg.native };
        let class = IClassOracleDispatcher { contract_address: cfg.native };

        // 2 of 3 quote pools live passes the liveness observation
        native_utils::setup_oracle_token(cfg, 2);

        let (price, directive) = native_utils::gated_fetches(cfg, cfg.oracle_token, 4).unwrap();
        assert_eq!(price, native_utils::ORACLE_TOKEN_PRICE.into(), "wrong price");
        assert(directive == BoundDirective::DownDoubling, 'wrong directive #1');

        // only 1 of 3 live: the next gated observation breaches
        cfg
            .mock_core
            .set_pool_liquidity(native_utils::canonical_quote_pool(cfg, cfg.oracle_token, *cfg.quote_tokens.at(0)), 0);
        start_cheat_block_timestamp_global(get_block_timestamp() + OBS_PERIOD);

        let mut spy = spy_events();

        let (_, directive) = class.fetch(cfg.oracle_token).unwrap();
        assert(directive == BoundDirective::UpFrozen, 'wrong directive #2');

        let state: LivenessState = native.get_liveness(cfg.oracle_token);
        assert(state.consecutive_live == 0, 'wrong live count');

        let zero_pool = PoolKey {
            token0: Zero::zero(), token1: Zero::zero(), fee: 0, tick_spacing: 0, extension: Zero::zero(),
        };
        spy
            .assert_emitted(
                @array![
                    (
                        cfg.native,
                        native_contract::Event::LivenessBreached(
                            native_contract::LivenessBreached { asset: cfg.oracle_token, pool: zero_pool },
                        ),
                    ),
                ],
            );
    }

    // Agreement for the oracle token is pairwise over the non-zero 60s legs: one leg moving
    // beyond 3% degrades, while the pessimistic median still prices
    #[test]
    fn test_oracle_token_leg_disagreement() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let class = IClassOracleDispatcher { contract_address: cfg.native };

        native_utils::setup_oracle_token(cfg, 3);

        let (_, directive) = native_utils::gated_fetches(cfg, cfg.oracle_token, 4).unwrap();
        assert(directive == BoundDirective::DownDoubling, 'setup not confirmed');

        // one 60s leg moves to 5.5 (10% off the other two legs at 5)
        ekubo_utils::set_pair_wad_price_for_period(
            cfg.mock_ekubo, cfg.oracle_token, *cfg.quote_tokens.at(0), SPOT_TWAP_DURATION, (11 * WAD_ONE / 2).into(),
        );

        let (price, directive) = class.fetch(cfg.oracle_token).unwrap();
        // pricing still works: the spot median filters the single moved leg
        assert_eq!(price, native_utils::ORACLE_TOKEN_PRICE.into(), "wrong price");
        assert(directive == BoundDirective::UpFrozen, 'wrong directive');
    }

    //
    // Tests - pricing error propagation
    //

    // A zero pessimistic median in the ekubo oracle propagates its error unchanged
    #[test]
    fn test_pricing_error_propagated() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let class = IClassOracleDispatcher { contract_address: cfg.native };

        // configured reference pool, but no extension quotes at all
        let pool: PoolKey = native_utils::eth_ref_pool(cfg);
        native_utils::set_reference_pool(cfg, cfg.eth, pool);

        let result = class.fetch(cfg.eth);
        assert(result.is_err(), 'fetch should fail');
        assert(result.unwrap_err() == 'EKB: Invalid price update', 'wrong err');
    }
}
