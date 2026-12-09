mod test_native_adapter {
    use access_control::{IAccessControlDispatcher, IAccessControlDispatcherTrait};
    use core::num::traits::Zero;
    use opus::external::ekubo::ekubo::SPOT_TWAP_DURATION;
    use opus::external::native_adapter::native_adapter::{OBS_PERIOD, REQUIRED_LIVE_OBS};
    use opus::external::native_adapter::{
        INativeAdapterDispatcher, INativeAdapterDispatcherTrait, native_adapter as native_contract,
    };
    use opus::external::roles::native_adapter_roles;
    use opus::interfaces::IClassAdapter::{IClassAdapterDispatcher, IClassAdapterDispatcherTrait};
    use opus::mock::mock_ekubo_core::IMockEkuboCoreDispatcherTrait;
    use opus::mock::mock_ekubo_oracle_extension::IMockEkuboOracleExtensionDispatcherTrait;
    use opus::tests::common;
    use opus::tests::external::utils::native_utils::NativeTestConfig;
    use opus::tests::external::utils::{ekubo_utils, native_utils};
    use opus::types::ekubo::PoolKey;
    use opus::types::{BoundDirective, ReferencePool, ReferencePoolState};
    use snforge_std::{
        CheatSpan, EventSpyAssertionsTrait, cheat_caller_address, spy_events, start_cheat_block_timestamp_global,
    };
    use starknet::{ContractAddress, get_block_timestamp};
    use wadray::{WAD_ONE, Wad};

    //
    // Tests - Deployment and setters
    //

    #[test]
    fn test_native_setup() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let native = INativeAdapterDispatcher { contract_address: cfg.native };
        let adapter = IClassAdapterDispatcher { contract_address: cfg.native };

        let native_ac = IAccessControlDispatcher { contract_address: cfg.native };
        assert_eq!(native_ac.get_admin(), native_utils::NAT_ADMIN, "wrong admin");
        assert_eq!(native_ac.get_roles(native_utils::NAT_ADMIN), native_adapter_roles::ADMIN, "wrong admin role");

        assert_eq!(adapter.get_name(), 'Native', "wrong name");

        let mut spy = spy_events();
        let pool: PoolKey = native_utils::setup_eth(cfg);
        // both pool tokens (ETH and the reference counterpart) have 18 decimals
        let reference_pool = ReferencePool {
            pool_key: pool,
            minimum_liquidity: native_utils::REF_POOL_LIQUIDITY,
            token0_decimals: 18,
            token1_decimals: 18,
        };
        assert_eq!(native.get_reference_pool(cfg.eth), reference_pool, "wrong reference pool");
        spy
            .assert_emitted(
                @array![
                    (
                        cfg.native,
                        native_contract::Event::ReferencePoolUpdated(
                            native_contract::ReferencePoolUpdated { asset: cfg.eth, reference_pool },
                        ),
                    ),
                ],
            );
    }

    #[test]
    #[should_panic(expected: 'Caller missing role')]
    fn test_set_reference_pool_unauthorized() {
        let cfg: NativeTestConfig = native_utils::native_deploy();

        let pool: PoolKey = native_utils::eth_ref_pool(cfg);
        cfg.mock_core.set_pool_liquidity(pool, native_utils::REF_POOL_LIQUIDITY);
        cfg.mock_core.set_pool_price(pool, ekubo_utils::TWO_POW_128);

        cheat_caller_address(cfg.native, common::BAD_GUY, CheatSpan::TargetCalls(1));
        INativeAdapterDispatcher { contract_address: cfg.native }
            .set_reference_pool(cfg.eth, pool, native_utils::REF_POOL_LIQUIDITY);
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
        native_utils::set_reference_pool(cfg, cfg.eth, pool, native_utils::REF_POOL_LIQUIDITY);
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
        native_utils::set_reference_pool(cfg, cfg.oracle_token, pool, native_utils::REF_POOL_LIQUIDITY);
    }

    // The pinned pool must contain the asset as one of its tokens
    #[test]
    #[should_panic(expected: 'NAT: Pool missing asset')]
    fn test_set_reference_pool_missing_asset_fail() {
        let cfg: NativeTestConfig = native_utils::native_deploy();

        // a well-formed pool of the counterpart token against an unrelated token
        let pool: PoolKey = PoolKey {
            token0: cfg.ref_quote, token1: cfg.oracle_token, ..native_utils::eth_ref_pool(cfg),
        };
        native_utils::set_reference_pool(cfg, cfg.eth, pool, native_utils::REF_POOL_LIQUIDITY);
    }

    // Config-time existence probe: a pool with no liquidity on Ekubo Core is rejected
    #[test]
    #[should_panic(expected: 'NAT: Liquidity below minimum')]
    fn test_set_reference_pool_zero_liquidity_fail() {
        let cfg: NativeTestConfig = native_utils::native_deploy();

        let pool: PoolKey = native_utils::eth_ref_pool(cfg);
        cfg.mock_core.set_pool_price(pool, ekubo_utils::TWO_POW_128);
        native_utils::set_reference_pool(cfg, cfg.eth, pool, native_utils::REF_POOL_LIQUIDITY);
    }

    // Config-time existence probe: an uninitialized pool (zero sqrt_ratio) is rejected
    #[test]
    #[should_panic(expected: 'NAT: Zero pool price')]
    fn test_set_reference_pool_zero_price_fail() {
        let cfg: NativeTestConfig = native_utils::native_deploy();

        let pool: PoolKey = native_utils::eth_ref_pool(cfg);
        cfg.mock_core.set_pool_liquidity(pool, native_utils::REF_POOL_LIQUIDITY);
        native_utils::set_reference_pool(cfg, cfg.eth, pool, native_utils::REF_POOL_LIQUIDITY);
    }

    // Config-time decimals check: a pool token past 18 decimals has no wad-scale price
    #[test]
    #[should_panic(expected: 'NAT: Too many decimals')]
    fn test_set_reference_pool_too_many_decimals_fail() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let counterpart: ContractAddress = common::deploy_token(
            'Wide Token', 'WIDE', 19, WAD_ONE.into(), common::ADMIN, Option::None,
        );

        let pool = PoolKey { token1: counterpart, ..native_utils::eth_ref_pool(cfg) };
        cfg.mock_core.set_pool_liquidity(pool, native_utils::REF_POOL_LIQUIDITY);
        cfg.mock_core.set_pool_price(pool, ekubo_utils::TWO_POW_128);
        native_utils::set_reference_pool(cfg, cfg.eth, pool, native_utils::REF_POOL_LIQUIDITY);
    }

    // Config-time pricing probe: every update prices the asset and its agreement leg in one call, so the
    // pin is rejected when the extension prices the asset at zero in either window, as it does here
    // with the TWAP window empty
    #[test]
    #[should_panic(expected: 'NAT: Pricing leg unavailable')]
    fn test_set_reference_pool_unpriced_asset_fail() {
        let cfg: NativeTestConfig = native_utils::native_deploy();

        let pool: PoolKey = native_utils::eth_ref_pool(cfg);
        cfg.mock_core.set_pool_liquidity(pool, native_utils::REF_POOL_LIQUIDITY);
        cfg.mock_core.set_pool_price(pool, ekubo_utils::TWO_POW_128);
        ekubo_utils::set_uniform_wad_price_for_period(
            cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, native_utils::ETH_PRICE.into(), SPOT_TWAP_DURATION,
        );
        ekubo_utils::set_pair_wad_price_for_period(
            cfg.mock_ekubo, cfg.eth, cfg.ref_quote, SPOT_TWAP_DURATION, native_utils::REF_PRICE.into(),
        );
        native_utils::set_reference_pool(cfg, cfg.eth, pool, native_utils::REF_POOL_LIQUIDITY);
    }

    // The same probe rejects an agreement leg priced at zero, which would diverge at every update
    #[test]
    #[should_panic(expected: 'NAT: Agreement leg unavailable')]
    fn test_set_reference_pool_unpriced_agreement_leg_fail() {
        let cfg: NativeTestConfig = native_utils::native_deploy();

        let pool: PoolKey = native_utils::eth_ref_pool(cfg);
        cfg.mock_core.set_pool_liquidity(pool, native_utils::REF_POOL_LIQUIDITY);
        cfg.mock_core.set_pool_price(pool, ekubo_utils::TWO_POW_128);
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, native_utils::ETH_PRICE.into());
        native_utils::set_reference_pool(cfg, cfg.eth, pool, native_utils::REF_POOL_LIQUIDITY);
    }

    // The decimals cached at configuration price the asset and scale both legs of the agreement
    // check, in either pool orientation: ETH (18 decimals) against a 6-decimal counterpart at a raw
    // 1:1 pool ratio is 10^12 counterpart units per ETH, and the extension leg set at 1 wad reads
    // back as 1 wad only with each token's decimals in its own place; swapped or equal decimals
    // misprice the asset or either leg by a factor of 10^12 or more
    #[test]
    fn test_reference_price_uses_cached_decimals() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.native };
        let counterpart: ContractAddress = common::deploy_token(
            'Six Decimals', 'SIX', 6, WAD_ONE.into(), common::ADMIN, Option::None,
        );
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, native_utils::ETH_PRICE.into());
        // the extension leg deliberately disagrees, so each fetch reports both prices
        ekubo_utils::set_pair_wad_price_for_period(
            cfg.mock_ekubo, cfg.eth, counterpart, SPOT_TWAP_DURATION, WAD_ONE.into(),
        );
        let expected_divergence = (
            cfg.native,
            native_contract::Event::ReferencePriceDiverged(
                native_contract::ReferencePriceDiverged {
                    asset: cfg.eth, extension_price: WAD_ONE.into(), reference_price: (1000000000000 * WAD_ONE).into(),
                },
            ),
        );

        // ETH as token0
        let pool = PoolKey { token1: counterpart, ..native_utils::eth_ref_pool(cfg) };
        cfg.mock_core.set_pool_liquidity(pool, native_utils::REF_POOL_LIQUIDITY);
        cfg.mock_core.set_pool_price(pool, ekubo_utils::TWO_POW_128);
        native_utils::set_reference_pool(cfg, cfg.eth, pool, native_utils::REF_POOL_LIQUIDITY);
        let reference_pool = INativeAdapterDispatcher { contract_address: cfg.native }.get_reference_pool(cfg.eth);
        assert(reference_pool.token0_decimals == 18 && reference_pool.token1_decimals == 6, 'wrong cached decimals');

        let mut spy = spy_events();
        let (price, _) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(price, native_utils::ETH_PRICE.into(), "wrong price, ETH as token0");
        spy.assert_emitted(@array![expected_divergence]);

        // ETH as token1: the same raw 1:1 ratio, read in the other direction
        let pool = PoolKey { token0: counterpart, token1: cfg.eth, ..native_utils::eth_ref_pool(cfg) };
        cfg.mock_core.set_pool_liquidity(pool, native_utils::REF_POOL_LIQUIDITY);
        cfg.mock_core.set_pool_price(pool, ekubo_utils::TWO_POW_128);
        native_utils::set_reference_pool(cfg, cfg.eth, pool, native_utils::REF_POOL_LIQUIDITY);

        let mut spy = spy_events();
        let (price, _) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(price, native_utils::ETH_PRICE.into(), "wrong price, ETH as token1");
        spy.assert_emitted(@array![expected_divergence]);
    }

    // Loop safety: an unconfigured non-oracle asset errors instead of panicking, and is never
    // priced: its reference-pool lookup runs first, so even an asset with no extension data at all
    // reports the configuration error
    #[test]
    fn test_fetch_unknown_asset() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.native };

        let result = common::fetch_one(adapter, cfg.eth);
        assert(result.is_err(), 'fetch should fail');
        assert_eq!(result.unwrap_err(), 'NAT: Unknown asset', "wrong err");
    }

    // One call prices a batch: each asset settles on its own branch (a pricing error, the oracle
    // token, an unknown asset, or a reference pool check against its own extension price), in input order
    #[test]
    fn test_fetch_batch_results_in_input_order() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.native };
        let price: Wad = native_utils::ETH_PRICE.into();
        // reference spot 1 wad; the extension leg agrees at 1 wad
        native_utils::setup_eth(cfg);

        // an asset whose market stopped quoting after its reference pool was pinned, and a priced asset with no
        // reference pool
        let unpriced: ContractAddress = common::deploy_token(
            'Unpriced', 'UNP', 18, WAD_ONE.into(), common::ADMIN, Option::None,
        );
        let unpriced_pool = PoolKey { token0: unpriced, ..native_utils::eth_ref_pool(cfg) };
        cfg.mock_core.set_pool_liquidity(unpriced_pool, native_utils::REF_POOL_LIQUIDITY);
        cfg.mock_core.set_pool_price(unpriced_pool, ekubo_utils::TWO_POW_128);
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, unpriced, cfg.quote_tokens, price);
        ekubo_utils::set_pair_wad_price_for_period(
            cfg.mock_ekubo, unpriced, cfg.ref_quote, SPOT_TWAP_DURATION, WAD_ONE.into(),
        );
        native_utils::set_reference_pool(cfg, unpriced, unpriced_pool, native_utils::REF_POOL_LIQUIDITY);
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, unpriced, cfg.quote_tokens, Zero::zero());
        let unknown: ContractAddress = common::deploy_token(
            'Unknown', 'UNK', 18, WAD_ONE.into(), common::ADMIN, Option::None,
        );
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, unknown, cfg.quote_tokens, price);

        // a second reference-pool asset whose extension leg diverges: 2 wad against a 1-wad spot
        let diverging: ContractAddress = common::deploy_token(
            'Diverging', 'DIV', 18, WAD_ONE.into(), common::ADMIN, Option::None,
        );
        let pool = PoolKey { token0: diverging, ..native_utils::eth_ref_pool(cfg) };
        cfg.mock_core.set_pool_liquidity(pool, native_utils::REF_POOL_LIQUIDITY);
        cfg.mock_core.set_pool_price(pool, ekubo_utils::TWO_POW_128);
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, diverging, cfg.quote_tokens, price);
        ekubo_utils::set_pair_wad_price_for_period(
            cfg.mock_ekubo, diverging, cfg.ref_quote, SPOT_TWAP_DURATION, (2 * WAD_ONE).into(),
        );
        native_utils::set_reference_pool(cfg, diverging, pool, native_utils::REF_POOL_LIQUIDITY);

        let mut spy = spy_events();
        let results = common::fetch_all(
            adapter, array![unpriced, diverging, cfg.oracle_token, unknown, cfg.eth].span(),
        );

        assert_eq!(results.len(), 5, "wrong result count");
        assert_eq!((*results.at(0)).unwrap_err(), 'NAT: No usable price', "unpriced should fail");
        // fresh listings are not yet sustained, so both reference pool checks degrade
        assert_eq!((*results.at(1)).unwrap(), (price, BoundDirective::UpFrozen), "wrong diverging result");
        assert_eq!(
            (*results.at(2)).unwrap(),
            (native_utils::ORACLE_TOKEN_PRICE.into(), BoundDirective::DownAccelerated),
            "wrong oracle token result",
        );
        assert_eq!((*results.at(3)).unwrap_err(), 'NAT: Unknown asset', "unknown should fail");
        assert_eq!((*results.at(4)).unwrap(), (price, BoundDirective::UpFrozen), "wrong eth result");

        // each reference pool check met its own extension price: only the diverging asset diverges
        let divergence = native_contract::ReferencePriceDiverged {
            asset: diverging, extension_price: (2 * WAD_ONE).into(), reference_price: WAD_ONE.into(),
        };
        spy.assert_emitted(@array![(cfg.native, native_contract::Event::ReferencePriceDiverged(divergence))]);
        spy
            .assert_not_emitted(
                @array![
                    (
                        cfg.native,
                        native_contract::Event::ReferencePriceDiverged(
                            native_contract::ReferencePriceDiverged { asset: cfg.eth, ..divergence },
                        ),
                    ),
                ],
            );
    }

    //
    // Tests - liveness
    //

    // Just-in-time liquidity: add liquidity, observe, remove — the next periodic observation
    // zeroes the counter
    #[test]
    fn test_jit_liveness() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let native = INativeAdapterDispatcher { contract_address: cfg.native };
        let adapter = IClassAdapterDispatcher { contract_address: cfg.native };

        let pool: PoolKey = native_utils::setup_eth(cfg);
        let start_ts: u64 = get_block_timestamp();

        let (price, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(price, native_utils::ETH_PRICE.into(), "wrong price");
        assert_eq!(directive, BoundDirective::UpFrozen, "wrong directive #1");

        let state: ReferencePoolState = native.get_reference_pool_state(cfg.eth);
        assert_eq!(state.consecutive_live_obs, 1, "wrong live count #1");
        assert_eq!(state.last_obs_ts, start_ts, "wrong obs ts #1");

        // liquidity vanishes; the next periodic observation catches it
        cfg.mock_core.set_pool_liquidity(pool, 0);
        start_cheat_block_timestamp_global(start_ts + OBS_PERIOD);

        let mut spy = spy_events();

        let (_, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(directive, BoundDirective::UpFrozen, "wrong directive #2");

        let state: ReferencePoolState = native.get_reference_pool_state(cfg.eth);
        assert_eq!(state.consecutive_live_obs, 0, "wrong live count #2");
        assert_eq!(state.last_obs_ts, start_ts + OBS_PERIOD, "wrong obs ts #2");

        spy
            .assert_emitted(
                @array![
                    (
                        cfg.native,
                        native_contract::Event::ReferencePoolLiquidityBelowMinimum(
                            native_contract::ReferencePoolLiquidityBelowMinimum {
                                asset: cfg.eth,
                                pool_key: pool,
                                minimum_liquidity: native_utils::REF_POOL_LIQUIDITY,
                                liquidity: 0,
                            },
                        ),
                    ),
                ],
            );
    }

    // Fail-safe bootstrap: a freshly configured asset starts degraded and needs
    // REQUIRED_LIVE_OBS consecutive periodic live observations before confirmation
    #[test]
    fn test_bootstrap_requires_sustained_liveness() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.native };

        native_utils::setup_eth(cfg);

        let mut spy = spy_events();

        let (_, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(directive, BoundDirective::UpFrozen, "wrong directive #1");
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

        // observations 2 through 7 are still short of REQUIRED_LIVE_OBS = 8
        let mut i: u8 = 1;
        while i != REQUIRED_LIVE_OBS - 1 {
            start_cheat_block_timestamp_global(get_block_timestamp() + OBS_PERIOD);
            let (_, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
            assert_eq!(directive, BoundDirective::UpFrozen, "wrong mid directive");
            i += 1;
        }

        // the 8th consecutive periodic live observation confirms
        start_cheat_block_timestamp_global(get_block_timestamp() + OBS_PERIOD);
        let (price, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(price, native_utils::ETH_PRICE.into(), "wrong price");
        assert_eq!(directive, BoundDirective::DownAccelerated, "wrong directive #8");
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

    // Observation rate limit: two fetches within one OBS_PERIOD record a single observation
    #[test]
    fn test_observation_rate_limit() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let native = INativeAdapterDispatcher { contract_address: cfg.native };
        let adapter = IClassAdapterDispatcher { contract_address: cfg.native };

        native_utils::setup_eth(cfg);
        let start_ts: u64 = get_block_timestamp();

        common::fetch_one(adapter, cfg.eth).unwrap();

        start_cheat_block_timestamp_global(start_ts + OBS_PERIOD - 1);
        common::fetch_one(adapter, cfg.eth).unwrap();

        let state: ReferencePoolState = native.get_reference_pool_state(cfg.eth);
        assert_eq!(state.consecutive_live_obs, 1, "second obs within period");
        assert_eq!(state.last_obs_ts, start_ts, "obs ts should not move");
    }

    //
    // Tests - agreement
    //

    // The agreement check keeps no memory of past divergences: the same fetch that detects
    // one emits ReferencePriceDiverged and returns UpFrozen; restoring agreement exits
    #[test]
    fn test_reference_divergence_and_recovery() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.native };

        native_utils::setup_eth(cfg);

        let (_, directive) = native_utils::periodic_fetches(cfg, cfg.eth, REQUIRED_LIVE_OBS.into()).unwrap();
        assert_eq!(directive, BoundDirective::DownAccelerated, "setup not confirmed");

        // extension spot leg moves 8.3% off the reference pool spot (1 wad), beyond EPSILON (5%)
        ekubo_utils::set_pair_wad_price_for_period(
            cfg.mock_ekubo, cfg.eth, cfg.ref_quote, SPOT_TWAP_DURATION, (WAD_ONE + WAD_ONE / 12).into(),
        );

        let mut spy = spy_events();

        let (_, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(directive, BoundDirective::UpFrozen, "should degrade on divergence");

        spy
            .assert_emitted(
                @array![
                    (
                        cfg.native,
                        native_contract::Event::ReferencePriceDiverged(
                            native_contract::ReferencePriceDiverged {
                                asset: cfg.eth,
                                extension_price: (WAD_ONE + WAD_ONE / 12).into(),
                                reference_price: WAD_ONE.into(),
                            },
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

        let (_, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(directive, BoundDirective::DownAccelerated, "should recover");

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

        // a zero extension price (no data for the pair) disagrees on its own: it deviates
        // from the positive reference by 100% of it, beyond EPSILON
        ekubo_utils::set_pair_wad_price_for_period(
            cfg.mock_ekubo, cfg.eth, cfg.ref_quote, SPOT_TWAP_DURATION, Zero::zero(),
        );

        let mut spy = spy_events();

        let (_, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(directive, BoundDirective::UpFrozen, "zero leg should degrade");

        spy
            .assert_emitted(
                @array![
                    (
                        cfg.native,
                        native_contract::Event::ReferencePriceDiverged(
                            native_contract::ReferencePriceDiverged {
                                asset: cfg.eth, extension_price: Zero::zero(), reference_price: WAD_ONE.into(),
                            },
                        ),
                    ),
                ],
            );
    }

    // Token1 orientation: with the asset as token1 and sqrt_ratio = 2^128 at equal decimals,
    // the inverted reference spot is exactly 1 wad — proven by the 5% agreement boundary
    #[test]
    fn test_token1_orientation() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.native };

        // asset deliberately as token1
        let pool = PoolKey {
            token0: cfg.ref_quote,
            token1: cfg.eth,
            fee: 0,
            tick_spacing: native_utils::TICK_SPACING,
            extension: native_utils::REF_EXTENSION,
        };
        cfg.mock_core.set_pool_liquidity(pool, native_utils::REF_POOL_LIQUIDITY);
        cfg.mock_core.set_pool_price(pool, ekubo_utils::TWO_POW_128);
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, native_utils::ETH_PRICE.into());
        // the agreement leg quotes the asset in the pool's other token (token0)
        ekubo_utils::set_pair_wad_price_for_period(
            cfg.mock_ekubo, cfg.eth, cfg.ref_quote, SPOT_TWAP_DURATION, WAD_ONE.into(),
        );
        native_utils::set_reference_pool(cfg, cfg.eth, pool, native_utils::REF_POOL_LIQUIDITY);

        let (_, directive) = native_utils::periodic_fetches(cfg, cfg.eth, REQUIRED_LIVE_OBS.into()).unwrap();
        assert_eq!(directive, BoundDirective::DownAccelerated, "wrong directive #1");

        // exactly at the 5% tolerance of a 1-wad reference: not exceeded
        ekubo_utils::set_pair_wad_price_for_period(
            cfg.mock_ekubo, cfg.eth, cfg.ref_quote, SPOT_TWAP_DURATION, (WAD_ONE + 5 * WAD_ONE / 100).into(),
        );
        let (_, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(directive, BoundDirective::DownAccelerated, "boundary should agree");

        // 6% off: exceeded
        ekubo_utils::set_pair_wad_price_for_period(
            cfg.mock_ekubo, cfg.eth, cfg.ref_quote, SPOT_TWAP_DURATION, (WAD_ONE + 3 * WAD_ONE / 50).into(),
        );
        let (_, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(directive, BoundDirective::UpFrozen, "should degrade");
    }

    // The agreement tolerance is EPSILON on top of the reference pool's fee: a 3.125% fee (2^128 / 32,
    // an exact Ray) admits a gap of 8.125% that a fee-less pool would degrade on
    #[test]
    fn test_agreement_tolerance_adds_reference_pool_fee() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.native };

        // 2^128 / 32: a 3.125% fee
        let fee: u128 = 0x8000000000000000000000000000000;
        let pool = PoolKey { fee, ..native_utils::eth_ref_pool(cfg) };
        cfg.mock_core.set_pool_liquidity(pool, native_utils::REF_POOL_LIQUIDITY);
        cfg.mock_core.set_pool_price(pool, ekubo_utils::TWO_POW_128);
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, native_utils::ETH_PRICE.into());

        // 6% off a 1-wad reference: beyond EPSILON alone, within EPSILON plus the fee
        ekubo_utils::set_pair_wad_price_for_period(
            cfg.mock_ekubo, cfg.eth, cfg.ref_quote, SPOT_TWAP_DURATION, (WAD_ONE + 6 * WAD_ONE / 100).into(),
        );
        native_utils::set_reference_pool(cfg, cfg.eth, pool, native_utils::REF_POOL_LIQUIDITY);
        let (_, directive) = native_utils::periodic_fetches(cfg, cfg.eth, REQUIRED_LIVE_OBS.into()).unwrap();
        assert_eq!(directive, BoundDirective::DownAccelerated, "fee should widen tolerance");

        // exactly at 8.125%: not exceeded; one wei above: exceeded
        let at_tolerance: Wad = (WAD_ONE + 8125 * WAD_ONE / 100000).into();
        ekubo_utils::set_pair_wad_price_for_period(
            cfg.mock_ekubo, cfg.eth, cfg.ref_quote, SPOT_TWAP_DURATION, at_tolerance,
        );
        let (_, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(directive, BoundDirective::DownAccelerated, "boundary should agree");

        ekubo_utils::set_pair_wad_price_for_period(
            cfg.mock_ekubo, cfg.eth, cfg.ref_quote, SPOT_TWAP_DURATION, at_tolerance + 1_u128.into(),
        );
        let (_, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(directive, BoundDirective::UpFrozen, "should degrade");
    }

    //
    // Tests - oracle token (zero per-asset config)
    //

    // The oracle token prices without any reference-pool config and without a market
    // check — the first fetch prices and confirms, and no observation state is written
    #[test]
    fn test_oracle_token_zero_config() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let native = INativeAdapterDispatcher { contract_address: cfg.native };
        let adapter = IClassAdapterDispatcher { contract_address: cfg.native };

        let (price, directive) = common::fetch_one(adapter, cfg.oracle_token).unwrap();
        assert_eq!(price, native_utils::ORACLE_TOKEN_PRICE.into(), "wrong price");
        assert_eq!(directive, BoundDirective::DownAccelerated, "wrong directive");

        // no liveness observations are recorded for the oracle token
        let state: ReferencePoolState = native.get_reference_pool_state(cfg.oracle_token);
        assert_eq!(state.consecutive_live_obs, 0, "wrong live count");
        assert_eq!(state.last_obs_ts, 0, "wrong obs ts");
    }

    // A reference pool drained (or uninitialized) after pinning: the zero reference price reads as
    // a divergence, so the asset still prices from its Ekubo leg with its upside frozen
    #[test]
    fn test_fetch_zero_reference_price_degrades() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.native };
        let pool: PoolKey = native_utils::setup_eth(cfg);

        let (_, directive) = native_utils::periodic_fetches(cfg, cfg.eth, REQUIRED_LIVE_OBS.into()).unwrap();
        assert_eq!(directive, BoundDirective::DownAccelerated, "setup not sustained");

        cfg.mock_core.set_pool_price(pool, Zero::zero());

        let (price, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(price, native_utils::ETH_PRICE.into(), "wrong price");
        assert_eq!(directive, BoundDirective::UpFrozen, "zero reference should degrade");
    }

    // A reference pool parked at Core's maximum price composes a reference price no Wad may hold:
    // an unusable magnitude is a divergence too, never an abort of the update
    #[test]
    fn test_fetch_extreme_reference_price_degrades() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.native };
        let pool: PoolKey = native_utils::setup_eth(cfg);

        let (_, directive) = native_utils::periodic_fetches(cfg, cfg.eth, REQUIRED_LIVE_OBS.into()).unwrap();
        assert_eq!(directive, BoundDirective::DownAccelerated, "setup not sustained");

        // Core's maximum sqrt ratio: its square, shifted right by 128, passes every bound
        cfg.mock_core.set_pool_price(pool, 6277100250585753475930931601400621808602321654880405518632);

        let (price, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(price, native_utils::ETH_PRICE.into(), "wrong price");
        assert_eq!(directive, BoundDirective::UpFrozen, "extreme reference should degrade");
    }

    // The agreement pair's read reverts, as the extension's does for a pair whose two pools' ticks add up
    // past the range: the failed read is a zero extension price, a divergence too, never an abort of the update
    #[test]
    fn test_fetch_reverting_agreement_read_degrades() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.native };
        native_utils::setup_eth(cfg);

        let (_, directive) = native_utils::periodic_fetches(cfg, cfg.eth, REQUIRED_LIVE_OBS.into()).unwrap();
        assert_eq!(directive, BoundDirective::DownAccelerated, "setup not sustained");

        cfg.mock_ekubo.next_get_price_x128_over_last_reverts(cfg.eth, cfg.ref_quote, SPOT_TWAP_DURATION);

        let (price, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(price, native_utils::ETH_PRICE.into(), "wrong price");
        assert_eq!(directive, BoundDirective::UpFrozen, "reverting agreement read should degrade");
    }

    //
    // Tests - pessimistic median
    //

    // The price is the lower of the asset's spot price and TWAP, whichever of the two it is
    #[test]
    fn test_fetch_prices_at_pessimistic_median() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.native };
        native_utils::setup_eth(cfg);

        let lower: Wad = (1900 * WAD_ONE).into();
        let higher: Wad = (2100 * WAD_ONE).into();

        set_eth_prices(cfg, higher, lower);
        let (price, _) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(price, lower, "wrong price below spot");

        set_eth_prices(cfg, lower, higher);
        let (price, _) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(price, lower, "wrong price below TWAP");
    }

    // ETH's quotes at `spot` over the spot window and at `twap` over the TWAP duration
    fn set_eth_prices(cfg: NativeTestConfig, spot: Wad, twap: Wad) {
        ekubo_utils::set_uniform_wad_price_for_period(
            cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, spot, SPOT_TWAP_DURATION,
        );
        ekubo_utils::set_uniform_wad_price_for_period(
            cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, twap, ekubo_utils::EKUBO_TWAP_DURATION,
        );
    }

    // A zero pessimistic median leaves the asset without a usable price
    #[test]
    fn test_fetch_no_usable_price() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.native };

        // a live reference pool, pinned while the market quoted, then no extension quotes at all
        native_utils::setup_eth(cfg);
        set_eth_prices(cfg, Zero::zero(), Zero::zero());

        let result = common::fetch_one(adapter, cfg.eth);
        assert(result.is_err(), 'fetch should fail');
        assert_eq!(result.unwrap_err(), 'NAT: No usable price', "wrong err");
    }

    //
    // Tests - minimum-liquidity liveness threshold and fetch gating
    //

    // A zero minimum is not a threshold
    #[test]
    #[should_panic(expected: 'NAT: Zero minimum liquidity')]
    fn test_set_reference_pool_zero_minimum_liquidity_fail() {
        let cfg: NativeTestConfig = native_utils::native_deploy();

        let pool: PoolKey = native_utils::eth_ref_pool(cfg);
        cfg.mock_core.set_pool_liquidity(pool, native_utils::REF_POOL_LIQUIDITY);
        cfg.mock_core.set_pool_price(pool, ekubo_utils::TWO_POW_128);
        native_utils::set_reference_pool(cfg, cfg.eth, pool, 0);
    }

    // fetch advances the liveness state machine, so it is restricted to the Seer's role
    #[test]
    #[should_panic(expected: 'Caller missing role')]
    fn test_fetch_requires_fetch_role() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let adapter = IClassAdapterDispatcher { contract_address: cfg.native };

        cheat_caller_address(cfg.native, 'no role caller'.try_into().unwrap(), CheatSpan::TargetCalls(1));
        common::fetch_one(adapter, cfg.oracle_token).unwrap();
    }

    // Nonzero liquidity below the configured minimum is dust, not a standing market: the
    // observation does not count as live and the asset degrades
    #[test]
    fn test_liveness_below_minimum_liquidity() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let native = INativeAdapterDispatcher { contract_address: cfg.native };
        let adapter = IClassAdapterDispatcher { contract_address: cfg.native };
        let pool: PoolKey = native_utils::setup_eth(cfg);

        let (_, directive) = native_utils::periodic_fetches(cfg, cfg.eth, REQUIRED_LIVE_OBS.into()).unwrap();
        assert_eq!(directive, BoundDirective::DownAccelerated, "setup not sustained");

        cfg.mock_core.set_pool_liquidity(pool, native_utils::REF_POOL_LIQUIDITY - 1);
        start_cheat_block_timestamp_global(get_block_timestamp() + OBS_PERIOD);

        let mut spy = spy_events();

        let (_, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(directive, BoundDirective::UpFrozen, "dust liquidity should degrade");

        let state: ReferencePoolState = native.get_reference_pool_state(cfg.eth);
        assert_eq!(state.consecutive_live_obs, 0, "dust counted as live");

        spy
            .assert_emitted(
                @array![
                    (
                        cfg.native,
                        native_contract::Event::ReferencePoolLiquidityBelowMinimum(
                            native_contract::ReferencePoolLiquidityBelowMinimum {
                                asset: cfg.eth,
                                pool_key: pool,
                                minimum_liquidity: native_utils::REF_POOL_LIQUIDITY,
                                liquidity: native_utils::REF_POOL_LIQUIDITY - 1,
                            },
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
    }

    // Re-pinning the reference pool starts the new venue from zero attestation: the old
    // pool's sustained streak is not inherited, and the fast lane re-arms only after
    // REQUIRED_LIVE_OBS fresh periodic observations
    #[test]
    fn test_reference_pool_swap_resets_liveness() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let native = INativeAdapterDispatcher { contract_address: cfg.native };
        let adapter = IClassAdapterDispatcher { contract_address: cfg.native };
        let pool_a: PoolKey = native_utils::setup_eth(cfg);

        let (_, directive) = native_utils::periodic_fetches(cfg, cfg.eth, REQUIRED_LIVE_OBS.into()).unwrap();
        assert_eq!(directive, BoundDirective::DownAccelerated, "setup not sustained");

        // same pair, different tick spacing: a distinct pool on the full-key mock core
        let pool_b: PoolKey = PoolKey { tick_spacing: native_utils::TICK_SPACING + 1, ..pool_a };
        cfg.mock_core.set_pool_liquidity(pool_b, native_utils::REF_POOL_LIQUIDITY);
        cfg.mock_core.set_pool_price(pool_b, ekubo_utils::TWO_POW_128);
        native_utils::set_reference_pool(cfg, cfg.eth, pool_b, native_utils::REF_POOL_LIQUIDITY);
        assert_eq!(native.get_reference_pool(cfg.eth).pool_key, pool_b, "pool not swapped");
        assert_eq!(native.get_reference_pool(cfg.eth).minimum_liquidity, native_utils::REF_POOL_LIQUIDITY, "wrong min");

        let (_, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(directive, BoundDirective::UpFrozen, "swap inherited sustained");

        let state: ReferencePoolState = native.get_reference_pool_state(cfg.eth);
        assert_eq!(state.consecutive_live_obs, 1, "streak not reset");

        let (_, directive) = native_utils::periodic_fetches(cfg, cfg.eth, REQUIRED_LIVE_OBS.into()).unwrap();
        assert_eq!(directive, BoundDirective::DownAccelerated, "no re-arm after bootstrap");
    }

    // Re-pinning an asset that is already degraded zeroes its liveness counters but keeps its
    // degraded flag (the flag tracks the asset, not the pool): no second DegradedModeEntered
    // without an Exited in between, and the exit fires once the new pool is sustained
    #[test]
    fn test_repin_degraded_asset_keeps_degraded_stream() {
        let cfg: NativeTestConfig = native_utils::native_deploy();
        let native = INativeAdapterDispatcher { contract_address: cfg.native };
        let adapter = IClassAdapterDispatcher { contract_address: cfg.native };
        let pool_a: PoolKey = native_utils::setup_eth(cfg);

        // a fresh listing degrades on its first fetch
        let (_, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(directive, BoundDirective::UpFrozen, "setup should degrade");

        let pool_b: PoolKey = PoolKey { tick_spacing: native_utils::TICK_SPACING + 1, ..pool_a };
        cfg.mock_core.set_pool_liquidity(pool_b, native_utils::REF_POOL_LIQUIDITY);
        cfg.mock_core.set_pool_price(pool_b, ekubo_utils::TWO_POW_128);
        native_utils::set_reference_pool(cfg, cfg.eth, pool_b, native_utils::REF_POOL_LIQUIDITY);

        let state: ReferencePoolState = native.get_reference_pool_state(cfg.eth);
        let expected_state = ReferencePoolState { consecutive_live_obs: 0, last_obs_ts: 0, was_degraded: true };
        assert_eq!(state, expected_state, "wrong re-pinned state");

        let entered = (
            cfg.native,
            native_contract::Event::DegradedModeEntered(native_contract::DegradedModeEntered { asset: cfg.eth }),
        );
        let mut spy = spy_events();

        let (_, directive) = common::fetch_one(adapter, cfg.eth).unwrap();
        assert_eq!(directive, BoundDirective::UpFrozen, "should stay degraded");
        spy.assert_not_emitted(@array![entered]);

        let (_, directive) = native_utils::periodic_fetches(cfg, cfg.eth, REQUIRED_LIVE_OBS.into()).unwrap();
        assert_eq!(directive, BoundDirective::DownAccelerated, "no exit after bootstrap");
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
}
