mod test_ekubo {
    use access_control::{IAccessControlDispatcher, IAccessControlDispatcherTrait};
    use core::num::traits::Zero;
    use opus::external::ekubo::ekubo::SPOT_TWAP_DURATION;
    use opus::external::ekubo::{IEkuboOracleDispatcher, IEkuboOracleDispatcherTrait, ekubo as ekubo_contract};
    use opus::external::roles::ekubo_roles;
    use opus::mock::mock_ekubo_oracle_extension::IMockEkuboOracleExtensionDispatcher;
    use opus::tests::common;
    use opus::tests::external::utils::ekubo_utils;
    use opus::tests::external::utils::ekubo_utils::EkuboTestConfig;
    use opus::types::{AssetInfo, RawPrices, TokenPair};
    use opus::utils::ekubo_oracle_adapter::{
        IEkuboOracleAdapterDispatcher, IEkuboOracleAdapterDispatcherTrait, ekubo_oracle_adapter_component,
    };
    use snforge_std::{CheatSpan, EventSpyAssertionsTrait, cheat_caller_address, spy_events};
    use starknet::ContractAddress;
    use wadray::{WAD_ONE, Wad};

    //
    // Tests - Deployment and setters
    //

    #[test]
    fn test_ekubo_setup() {
        let EkuboTestConfig { ekubo, mock_ekubo, .. } = ekubo_utils::ekubo_deploy(Option::None, Option::None);

        let ekubo_ac = IAccessControlDispatcher { contract_address: ekubo };
        let admin: ContractAddress = common::EKUBO_ADMIN;

        assert_eq!(ekubo_ac.get_admin(), admin, "wrong admin");
        assert_eq!(ekubo_ac.get_roles(admin), ekubo_roles::ADMIN, "wrong admin role");

        let adapter = IEkuboOracleAdapterDispatcher { contract_address: ekubo };
        assert_eq!(adapter.get_oracle_extension(), mock_ekubo.contract_address, "wrong oracle extension");
        assert_eq!(adapter.get_twap_duration(), ekubo_utils::EKUBO_TWAP_DURATION, "wrong twap duration");
    }

    #[test]
    #[should_panic(expected: 'Caller missing role')]
    fn test_set_oracle_extension_unauthorized() {
        let EkuboTestConfig { ekubo, .. } = ekubo_utils::ekubo_deploy(Option::None, Option::None);
        let adapter = IEkuboOracleAdapterDispatcher { contract_address: ekubo };

        cheat_caller_address(ekubo, common::BAD_GUY, CheatSpan::TargetCalls(1));
        adapter.set_oracle_extension(Zero::zero());
    }

    #[test]
    #[should_panic(expected: 'Caller missing role')]
    fn test_set_quote_tokens_unauthorized() {
        let EkuboTestConfig { ekubo, quote_tokens, .. } = ekubo_utils::ekubo_deploy(Option::None, Option::None);
        let adapter = IEkuboOracleAdapterDispatcher { contract_address: ekubo };

        cheat_caller_address(ekubo, common::BAD_GUY, CheatSpan::TargetCalls(1));
        adapter.set_quote_tokens(quote_tokens);
    }

    #[test]
    #[should_panic(expected: 'Caller missing role')]
    fn test_set_twap_duration_unauthorized() {
        let EkuboTestConfig { ekubo, .. } = ekubo_utils::ekubo_deploy(Option::None, Option::None);
        let adapter = IEkuboOracleAdapterDispatcher { contract_address: ekubo };

        cheat_caller_address(ekubo, common::BAD_GUY, CheatSpan::TargetCalls(1));
        adapter.set_twap_duration(ekubo_oracle_adapter_component::MIN_TWAP_DURATION + 1);
    }

    //
    // Tests - Functionality
    //

    // Each window's median is reported as is: the 60s (spot) legs are all set above the 6h (TWAP) legs,
    // so a window mix-up or any pessimism applied here would show
    #[test]
    fn test_fetch_raw_prices_window_medians() {
        let token_class = common::declare_token();
        let EkuboTestConfig {
            ekubo, mock_ekubo, quote_tokens,
        } = ekubo_utils::ekubo_deploy(Option::None, Option::Some(token_class));
        let oracle = IEkuboOracleDispatcher { contract_address: ekubo };

        let eth = common::eth_token_deploy(Option::Some(token_class));

        let twap_legs: Span<Wad> = array![(1000 * WAD_ONE).into(), (995 * WAD_ONE).into(), (1005 * WAD_ONE).into()]
            .span();
        let spot_legs: Span<Wad> = array![(1050 * WAD_ONE).into(), (1045 * WAD_ONE).into(), (1055 * WAD_ONE).into()]
            .span();
        ekubo_utils::set_wad_prices_for_period(
            mock_ekubo, eth, quote_tokens, twap_legs, ekubo_utils::EKUBO_TWAP_DURATION,
        );
        ekubo_utils::set_wad_prices_for_period(mock_ekubo, eth, quote_tokens, spot_legs, SPOT_TWAP_DURATION);

        let raw_prices: RawPrices = fetch_eth_raw_prices(oracle, eth);
        let expected = RawPrices { spot: (1050 * WAD_ONE).into(), twap: (1000 * WAD_ONE).into() };
        assert_eq!(raw_prices, expected, "wrong window medians");
    }

    // A zero leg participates in its window's median unchanged: median(0, a, b) = min(a, b)
    #[test]
    fn test_fetch_raw_prices_one_zero_leg() {
        let token_class = common::declare_token();
        let EkuboTestConfig {
            ekubo, mock_ekubo, quote_tokens,
        } = ekubo_utils::ekubo_deploy(Option::None, Option::Some(token_class));
        let oracle = IEkuboOracleDispatcher { contract_address: ekubo };

        let eth = common::eth_token_deploy(Option::Some(token_class));

        // the first quote token's (DAI) quote is zero over both windows; the other two are non-zero
        let legs: Span<Wad> = array![Zero::zero(), (1000 * WAD_ONE).into(), (1010 * WAD_ONE).into()].span();
        ekubo_utils::set_wad_prices_for_period(mock_ekubo, eth, quote_tokens, legs, SPOT_TWAP_DURATION);
        ekubo_utils::set_wad_prices_for_period(mock_ekubo, eth, quote_tokens, legs, ekubo_utils::EKUBO_TWAP_DURATION);

        // both windows' medians are median(0, 1000, 1010) = 1000 = min of the non-zero legs
        let mut spy = spy_events();
        let raw_prices: RawPrices = fetch_eth_raw_prices(oracle, eth);
        let expected = RawPrices { spot: (1000 * WAD_ONE).into(), twap: (1000 * WAD_ONE).into() };
        assert_eq!(raw_prices, expected, "wrong zero-leg medians");

        // the quote pool without data is named at each window
        let unusable = |duration: u64| {
            (
                ekubo,
                ekubo_contract::Event::EkuboOracleAdapterEvent(
                    ekubo_oracle_adapter_component::Event::UnusableOracleTokenPrice(
                        ekubo_oracle_adapter_component::UnusableOracleTokenPrice {
                            quote_token: *quote_tokens.at(0), duration, price_x128: Zero::zero(),
                        },
                    ),
                ),
            )
        };
        spy.assert_emitted(@array![unusable(SPOT_TWAP_DURATION), unusable(ekubo_utils::EKUBO_TWAP_DURATION)]);
    }

    // Dead pairs in different windows do not compound: a missing spot quote only dents the spot
    // median and a missing TWAP quote only dents the TWAP median
    #[test]
    fn test_fetch_raw_prices_cross_zero_quotes() {
        let token_class = common::declare_token();
        let EkuboTestConfig {
            ekubo, mock_ekubo, quote_tokens,
        } = ekubo_utils::ekubo_deploy(Option::None, Option::Some(token_class));
        let oracle = IEkuboOracleDispatcher { contract_address: ekubo };

        let eth = common::eth_token_deploy(Option::Some(token_class));

        // spot: DAI zero, USDC 2000, USDT 3000 -> median = min of the non-zero pair = 2000
        let spot_legs: Span<Wad> = array![Zero::zero(), (2000 * WAD_ONE).into(), (3000 * WAD_ONE).into()].span();
        ekubo_utils::set_wad_prices_for_period(mock_ekubo, eth, quote_tokens, spot_legs, SPOT_TWAP_DURATION);
        // TWAP: DAI 4000, USDC zero, USDT 5000 -> median = min of the non-zero pair = 4000
        let twap_legs: Span<Wad> = array![(4000 * WAD_ONE).into(), Zero::zero(), (5000 * WAD_ONE).into()].span();
        ekubo_utils::set_wad_prices_for_period(
            mock_ekubo, eth, quote_tokens, twap_legs, ekubo_utils::EKUBO_TWAP_DURATION,
        );

        let raw_prices: RawPrices = fetch_eth_raw_prices(oracle, eth);
        let expected = RawPrices { spot: (2000 * WAD_ONE).into(), twap: (4000 * WAD_ONE).into() };
        assert_eq!(raw_prices, expected, "wrong cross-zero medians");
    }

    // A window missing two quotes prices at zero, and leaves the other window's price alone
    #[test]
    fn test_fetch_raw_prices_two_zero_quotes() {
        let token_class = common::declare_token();
        let EkuboTestConfig {
            ekubo, mock_ekubo, quote_tokens,
        } = ekubo_utils::ekubo_deploy(Option::None, Option::Some(token_class));
        let oracle = IEkuboOracleDispatcher { contract_address: ekubo };

        let eth = common::eth_token_deploy(Option::Some(token_class));

        // spot: DAI and USDC zero, USDT 1000 -> median 0; TWAP: DAI 2001, USDC 2000, USDT 2002 -> median 2001
        let spot_legs: Span<Wad> = array![Zero::zero(), Zero::zero(), (1000 * WAD_ONE).into()].span();
        let twap_legs: Span<Wad> = array![(2001 * WAD_ONE).into(), (2000 * WAD_ONE).into(), (2002 * WAD_ONE).into()]
            .span();
        ekubo_utils::set_wad_prices_for_period(mock_ekubo, eth, quote_tokens, spot_legs, SPOT_TWAP_DURATION);
        ekubo_utils::set_wad_prices_for_period(
            mock_ekubo, eth, quote_tokens, twap_legs, ekubo_utils::EKUBO_TWAP_DURATION,
        );

        let raw_prices: RawPrices = fetch_eth_raw_prices(oracle, eth);
        let expected = RawPrices { spot: Zero::zero(), twap: (2001 * WAD_ONE).into() };
        assert_eq!(raw_prices, expected, "wrong two-zero medians");
    }

    // One call prices a batch: each result belongs to its asset, in input order, and an asset
    // without quotes prices at zero alone
    #[test]
    fn test_fetch_raw_prices_batch() {
        let token_class = common::declare_token();
        let EkuboTestConfig {
            ekubo, mock_ekubo, quote_tokens,
        } = ekubo_utils::ekubo_deploy(Option::None, Option::Some(token_class));
        let oracle = IEkuboOracleDispatcher { contract_address: ekubo };

        let eth = common::eth_token_deploy(Option::Some(token_class));
        let wbtc = common::wbtc_token_deploy(Option::Some(token_class));
        let eth_price: Wad = (1000 * WAD_ONE).into();
        ekubo_utils::set_uniform_wad_price(mock_ekubo, eth, quote_tokens, eth_price);

        let assets: Span<AssetInfo> = array![
            AssetInfo { address: wbtc, decimals: 8 }, AssetInfo { address: eth, decimals: 18 },
        ]
            .span();
        let raw_prices: Span<RawPrices> = oracle.fetch_raw_prices(assets);

        let expected: Span<RawPrices> = array![
            RawPrices { spot: Zero::zero(), twap: Zero::zero() }, RawPrices { spot: eth_price, twap: eth_price },
        ]
            .span();
        assert_eq!(raw_prices, expected, "wrong batched prices");
    }

    #[test]
    fn test_fetch_raw_prices_and_pair_prices() {
        let token_class = common::declare_token();
        let EkuboTestConfig {
            ekubo, mock_ekubo, quote_tokens,
        } = ekubo_utils::ekubo_deploy(Option::None, Option::Some(token_class));
        let ekubo_oracle = IEkuboOracleDispatcher { contract_address: ekubo };

        let eth = common::eth_token_deploy(Option::Some(token_class));

        ekubo_utils::set_pair_wad_price_for_period(
            mock_ekubo, eth, *quote_tokens.at(1), SPOT_TWAP_DURATION, (1001 * WAD_ONE).into(),
        );
        ekubo_utils::set_pair_wad_price_for_period(
            mock_ekubo, eth, *quote_tokens.at(0), SPOT_TWAP_DURATION, (1000 * WAD_ONE).into(),
        );

        // converted pair prices in input order, against any counterpart token; an unpriced pair
        // returns zero (ETH 18, DAI 18, USDC 6, WBTC 8 decimals)
        let wbtc = common::wbtc_token_deploy(Option::Some(token_class));
        let pairs: Span<TokenPair> = array![
            TokenPair { asset: eth, asset_decimals: 18, counterpart: *quote_tokens.at(1), counterpart_decimals: 6 },
            TokenPair { asset: eth, asset_decimals: 18, counterpart: wbtc, counterpart_decimals: 8 },
            TokenPair { asset: eth, asset_decimals: 18, counterpart: *quote_tokens.at(0), counterpart_decimals: 18 },
        ]
            .span();
        // the decimals are the caller's, so a report of an unpriced pair names the caller
        let caller: ContractAddress = 'class adapter'.try_into().unwrap();
        let mut spy = spy_events();
        cheat_caller_address(ekubo, caller, CheatSpan::TargetCalls(1));
        let (_, pair_prices): (Span<RawPrices>, Span<Wad>) = ekubo_oracle
            .fetch_raw_prices_and_pair_prices(array![].span(), pairs, SPOT_TWAP_DURATION);
        assert_eq!(
            pair_prices,
            array![(1001 * WAD_ONE).into(), Zero::zero(), (1000 * WAD_ONE).into()].span(),
            "wrong pair prices",
        );

        spy
            .assert_emitted(
                @array![
                    (
                        ekubo,
                        ekubo_contract::Event::EkuboOracleAdapterEvent(
                            ekubo_oracle_adapter_component::Event::UnusableQuoteLeg(
                                ekubo_oracle_adapter_component::UnusableQuoteLeg {
                                    caller,
                                    base: eth,
                                    quote: wbtc,
                                    duration: SPOT_TWAP_DURATION,
                                    price_x128: Zero::zero(),
                                },
                            ),
                        ),
                    ),
                ],
            );
    }

    fn fetch_eth_raw_prices(oracle: IEkuboOracleDispatcher, eth: ContractAddress) -> RawPrices {
        *oracle.fetch_raw_prices(array![AssetInfo { address: eth, decimals: 18 }].span()).at(0)
    }

    //
    // Tests - Cached oracle token prices
    //

    // Any caller may clear, since clearing only makes the next batch read the extension again; the Seer clears at the
    // end of every update. Both windows' prices are read back, so a clear that left either cached would show
    #[test]
    fn test_clear_oracle_token_prices() {
        let EkuboTestConfig { ekubo, mock_ekubo, quote_tokens } = ekubo_utils::ekubo_deploy(Option::None, Option::None);
        let oracle = IEkuboOracleDispatcher { contract_address: ekubo };
        let oracle_token: ContractAddress = ekubo_utils::oracle_token(mock_ekubo);
        let batch: Span<AssetInfo> = array![
            AssetInfo { address: oracle_token, decimals: ekubo_utils::ORACLE_TOKEN_DECIMALS },
        ]
            .span();

        let half: Wad = (WAD_ONE / 2).into();
        let quarter: Wad = (WAD_ONE / 4).into();
        set_oracle_token_prices(mock_ekubo, oracle_token, quote_tokens, half, quarter);
        oracle.fetch_raw_prices(batch);

        let one: Wad = WAD_ONE.into();
        let three_quarters: Wad = (3 * WAD_ONE / 4).into();
        set_oracle_token_prices(mock_ekubo, oracle_token, quote_tokens, one, three_quarters);
        cheat_caller_address(ekubo, common::BAD_GUY, CheatSpan::TargetCalls(1));
        IEkuboOracleDispatcher { contract_address: ekubo }.clear_oracle_token_prices();

        let expected = RawPrices { spot: one, twap: three_quarters };
        assert_eq!(*oracle.fetch_raw_prices(batch).at(0), expected, "cached prices outlived clear");
    }

    // The oracle token's price in every quote token: `spot` over the spot window and `twap` over the stored TWAP
    // duration. The legs are ranked as an 18-decimal oracle token's, so the mock's 6-decimal one ranks past the
    // usable bound above one quote token: each price is at most one
    fn set_oracle_token_prices(
        mock_ekubo: IMockEkuboOracleExtensionDispatcher,
        oracle_token: ContractAddress,
        quote_tokens: Span<ContractAddress>,
        spot: Wad,
        twap: Wad,
    ) {
        ekubo_utils::set_wad_prices_for_period(
            mock_ekubo, oracle_token, quote_tokens, array![spot, spot, spot].span(), SPOT_TWAP_DURATION,
        );
        ekubo_utils::set_wad_prices_for_period(
            mock_ekubo, oracle_token, quote_tokens, array![twap, twap, twap].span(), ekubo_utils::EKUBO_TWAP_DURATION,
        );
    }
}
