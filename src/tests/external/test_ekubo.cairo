mod test_ekubo {
    use access_control::{IAccessControlDispatcher, IAccessControlDispatcherTrait};
    use core::num::traits::Zero;
    use opus::external::ekubo::ekubo::SPOT_TWAP_DURATION;
    use opus::external::ekubo::{IEkuboOracleDispatcher, IEkuboOracleDispatcherTrait, ekubo as ekubo_contract};
    use opus::external::roles::ekubo_roles;
    use opus::interfaces::IEkuboReferencePool::{IEkuboReferencePoolDispatcher, IEkuboReferencePoolDispatcherTrait};
    use opus::interfaces::IOracle::{IOracleDispatcher, IOracleDispatcherTrait};
    use opus::mock::mock_ekubo_oracle_extension::IMockEkuboOracleExtensionDispatcher;
    use opus::tests::common;
    use opus::tests::external::utils::ekubo_utils;
    use opus::tests::external::utils::ekubo_utils::EkuboTestConfig;
    use opus::types::{AssetInfo, TokenPair};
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
        let oracle = IOracleDispatcher { contract_address: ekubo };

        let ekubo_ac = IAccessControlDispatcher { contract_address: ekubo };
        let admin: ContractAddress = common::EKUBO_ADMIN;

        assert(ekubo_ac.get_admin() == admin, 'wrong admin');
        assert(ekubo_ac.get_roles(admin) == ekubo_roles::ADMIN, 'wrong admin role');

        assert(oracle.get_name() == 'Ekubo', 'wrong name');
        let oracles: Span<ContractAddress> = array![mock_ekubo.contract_address].span();
        assert(oracle.get_oracles() == oracles, 'wrong oracle addresses');

        let adapter = IEkuboOracleAdapterDispatcher { contract_address: ekubo };
        assert(adapter.get_twap_duration() == ekubo_utils::EKUBO_TWAP_DURATION, 'wrong twap duration');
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

    // The 60s (spot) legs are all set ABOVE the 6h (long) legs, so the spot median exceeds
    // the long median and the pessimistic min takes the latter: the exact 6h median.
    #[test]
    fn test_fetch_price_pessimistic_median() {
        let token_class = common::declare_token();
        let EkuboTestConfig {
            ekubo, mock_ekubo, quote_tokens,
        } = ekubo_utils::ekubo_deploy(Option::None, Option::Some(token_class));
        let oracle = IOracleDispatcher { contract_address: ekubo };

        let eth = common::eth_token_deploy(Option::Some(token_class));

        let long_prices: Span<Wad> = array![(1000 * WAD_ONE).into(), (995 * WAD_ONE).into(), (1005 * WAD_ONE).into()]
            .span();
        let spot_prices: Span<Wad> = array![(1050 * WAD_ONE).into(), (1045 * WAD_ONE).into(), (1055 * WAD_ONE).into()]
            .span();
        ekubo_utils::set_wad_prices_for_period(
            mock_ekubo, eth, quote_tokens, long_prices, ekubo_utils::EKUBO_TWAP_DURATION,
        );
        ekubo_utils::set_wad_prices_for_period(mock_ekubo, eth, quote_tokens, spot_prices, SPOT_TWAP_DURATION);

        let result: Result<Wad, felt252> = *oracle
            .fetch_prices(array![AssetInfo { address: eth, decimals: 18 }].span())
            .at(0);
        assert(result.is_ok(), 'fetch price failed');
        // min(median(60s legs), median(6h legs)) = min(1050, 1000) = the 6h median
        assert_eq!(result.unwrap(), (1000 * WAD_ONE).into(), "wrong pessimistic median");
    }

    // A zero leg participates in its duration's median unchanged: median(0, a, b) = min(a, b)
    #[test]
    fn test_fetch_price_one_zero_leg() {
        let token_class = common::declare_token();
        let EkuboTestConfig {
            ekubo, mock_ekubo, quote_tokens,
        } = ekubo_utils::ekubo_deploy(Option::None, Option::Some(token_class));
        let oracle = IOracleDispatcher { contract_address: ekubo };

        let eth = common::eth_token_deploy(Option::Some(token_class));

        // the first quote token's (DAI) quote is zero at both durations; the other two are non-zero
        let prices: Span<Wad> = array![Zero::zero(), (1000 * WAD_ONE).into(), (1010 * WAD_ONE).into()].span();
        ekubo_utils::set_wad_prices_for_period(mock_ekubo, eth, quote_tokens, prices, SPOT_TWAP_DURATION);
        ekubo_utils::set_wad_prices_for_period(mock_ekubo, eth, quote_tokens, prices, ekubo_utils::EKUBO_TWAP_DURATION);

        let result: Result<Wad, felt252> = *oracle
            .fetch_prices(array![AssetInfo { address: eth, decimals: 18 }].span())
            .at(0);
        assert(result.is_ok(), 'fetch price failed');
        // both duration medians are median(0, 1000, 1010) = 1000 = min of the non-zero legs
        assert_eq!(result.unwrap(), (1000 * WAD_ONE).into(), "wrong zero-leg median");
    }

    // Dead pairs in different durations do not compound: a missing spot quote only dents
    // the spot median and a missing long quote only dents the long median
    #[test]
    fn test_fetch_price_cross_zero_quotes() {
        let token_class = common::declare_token();
        let EkuboTestConfig {
            ekubo, mock_ekubo, quote_tokens,
        } = ekubo_utils::ekubo_deploy(Option::None, Option::Some(token_class));
        let oracle = IOracleDispatcher { contract_address: ekubo };

        let eth = common::eth_token_deploy(Option::Some(token_class));

        // spot: DAI zero, USDC 2000, USDT 3000 -> median = min of the non-zero pair = 2000
        let spot_prices: Span<Wad> = array![Zero::zero(), (2000 * WAD_ONE).into(), (3000 * WAD_ONE).into()].span();
        ekubo_utils::set_wad_prices_for_period(mock_ekubo, eth, quote_tokens, spot_prices, SPOT_TWAP_DURATION);
        // long: DAI 4000, USDC zero, USDT 5000 -> median = min of the non-zero pair = 4000
        let long_prices: Span<Wad> = array![(4000 * WAD_ONE).into(), Zero::zero(), (5000 * WAD_ONE).into()].span();
        ekubo_utils::set_wad_prices_for_period(
            mock_ekubo, eth, quote_tokens, long_prices, ekubo_utils::EKUBO_TWAP_DURATION,
        );

        let result: Result<Wad, felt252> = *oracle
            .fetch_prices(array![AssetInfo { address: eth, decimals: 18 }].span())
            .at(0);
        assert(result.is_ok(), 'fetch price failed');
        // min(median(0, 2000, 3000), median(4000, 0, 5000)) = min(2000, 4000) = 2000
        assert_eq!(result.unwrap(), (2000 * WAD_ONE).into(), "wrong cross-zero median");
    }

    #[test]
    fn test_fetch_price_all_zero_legs_fail() {
        let token_class = common::declare_token();
        let EkuboTestConfig { ekubo, .. } = ekubo_utils::ekubo_deploy(Option::None, Option::Some(token_class));
        let oracle = IOracleDispatcher { contract_address: ekubo };

        let eth = common::eth_token_deploy(Option::Some(token_class));

        let mut spy = spy_events();

        let result: Result<Wad, felt252> = *oracle
            .fetch_prices(array![AssetInfo { address: eth, decimals: 18 }].span())
            .at(0);
        assert(result.is_err(), 'fetch price should fail');
        assert(result.unwrap_err() == 'EKB: Invalid price update', 'wrong err');

        spy
            .assert_emitted(
                @array![
                    (
                        ekubo,
                        ekubo_contract::Event::InvalidPriceUpdate(
                            ekubo_contract::InvalidPriceUpdate {
                                yang: eth, spot_median_quote: Zero::zero(), long_median_quote: Zero::zero(),
                            },
                        ),
                    ),
                ],
            );
    }

    // The failure event reports each window's median quote: here the spot median is zero and the long one is not, so
    // a window mix-up shows
    #[test]
    fn test_fetch_price_two_zero_quotes_fail() {
        let token_class = common::declare_token();
        let EkuboTestConfig {
            ekubo, mock_ekubo, quote_tokens,
        } = ekubo_utils::ekubo_deploy(Option::None, Option::Some(token_class));
        let oracle = IOracleDispatcher { contract_address: ekubo };

        let eth = common::eth_token_deploy(Option::Some(token_class));

        // spot: DAI and USDC zero, USDT 1000 -> median 0; long: DAI 2001, USDC 2000, USDT 2002 -> median 2001
        let spot_quotes: Span<Wad> = array![Zero::zero(), Zero::zero(), (1000 * WAD_ONE).into()].span();
        let long_quotes: Span<Wad> = array![(2001 * WAD_ONE).into(), (2000 * WAD_ONE).into(), (2002 * WAD_ONE).into()]
            .span();
        ekubo_utils::set_wad_prices_for_period(mock_ekubo, eth, quote_tokens, spot_quotes, SPOT_TWAP_DURATION);
        ekubo_utils::set_wad_prices_for_period(
            mock_ekubo, eth, quote_tokens, long_quotes, ekubo_utils::EKUBO_TWAP_DURATION,
        );

        let mut spy = spy_events();
        let result: Result<Wad, felt252> = *oracle
            .fetch_prices(array![AssetInfo { address: eth, decimals: 18 }].span())
            .at(0);
        assert(result.unwrap_err() == 'EKB: Invalid price update', 'wrong err');

        spy
            .assert_emitted(
                @array![
                    (
                        ekubo,
                        ekubo_contract::Event::InvalidPriceUpdate(
                            ekubo_contract::InvalidPriceUpdate {
                                yang: eth, spot_median_quote: Zero::zero(), long_median_quote: (2001 * WAD_ONE).into(),
                            },
                        ),
                    ),
                ],
            );
    }

    // One call prices a batch: each result belongs to its asset, in input order, and an unpriced
    // asset fails alone
    #[test]
    fn test_fetch_prices_batch() {
        let token_class = common::declare_token();
        let EkuboTestConfig {
            ekubo, mock_ekubo, quote_tokens,
        } = ekubo_utils::ekubo_deploy(Option::None, Option::Some(token_class));
        let oracle = IOracleDispatcher { contract_address: ekubo };

        let eth = common::eth_token_deploy(Option::Some(token_class));
        let wbtc = common::wbtc_token_deploy(Option::Some(token_class));
        ekubo_utils::set_uniform_wad_price(mock_ekubo, eth, quote_tokens, (1000 * WAD_ONE).into());

        let mut spy = spy_events();
        let assets: Span<AssetInfo> = array![
            AssetInfo { address: wbtc, decimals: 8 }, AssetInfo { address: eth, decimals: 18 },
        ]
            .span();
        let results: Span<Result<Wad, felt252>> = oracle.fetch_prices(assets);

        assert_eq!(results.len(), 2, "wrong result count");
        assert((*results.at(0)).unwrap_err() == 'EKB: Invalid price update', 'unpriced asset should fail');
        assert_eq!((*results.at(1)).unwrap(), (1000 * WAD_ONE).into(), "wrong batched price");
        spy
            .assert_emitted(
                @array![
                    (
                        ekubo,
                        ekubo_contract::Event::InvalidPriceUpdate(
                            ekubo_contract::InvalidPriceUpdate {
                                yang: wbtc, spot_median_quote: Zero::zero(), long_median_quote: Zero::zero(),
                            },
                        ),
                    ),
                ],
            );
    }

    #[test]
    fn test_pair_price_view() {
        let token_class = common::declare_token();
        let EkuboTestConfig {
            ekubo, mock_ekubo, quote_tokens,
        } = ekubo_utils::ekubo_deploy(Option::None, Option::Some(token_class));
        let pair_price_view = IEkuboReferencePoolDispatcher { contract_address: ekubo };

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
        let prices: Span<Wad> = pair_price_view.get_pair_prices(pairs, SPOT_TWAP_DURATION);
        assert_eq!(
            prices, array![(1001 * WAD_ONE).into(), Zero::zero(), (1000 * WAD_ONE).into()].span(), "wrong pair prices",
        );
    }

    //
    // Tests - Cached oracle token prices
    //

    // Any caller may clear, since clearing only makes the next batch read the extension again; the Seer clears at the
    // end of every update. The oracle token prices at min(spot, TWAP) of its prices in the quote tokens, so a clear
    // that left either window cached would show
    #[test]
    fn test_clear_oracle_token_prices() {
        let EkuboTestConfig { ekubo, mock_ekubo, quote_tokens } = ekubo_utils::ekubo_deploy(Option::None, Option::None);
        let oracle = IOracleDispatcher { contract_address: ekubo };
        let oracle_token: ContractAddress = ekubo_utils::oracle_token(mock_ekubo);
        let batch: Span<AssetInfo> = array![
            AssetInfo { address: oracle_token, decimals: ekubo_utils::ORACLE_TOKEN_DECIMALS },
        ]
            .span();

        set_oracle_token_prices(mock_ekubo, oracle_token, quote_tokens, 2, 1);
        oracle.fetch_prices(batch);

        set_oracle_token_prices(mock_ekubo, oracle_token, quote_tokens, 4, 3);
        cheat_caller_address(ekubo, common::BAD_GUY, CheatSpan::TargetCalls(1));
        IEkuboOracleDispatcher { contract_address: ekubo }.clear_oracle_token_prices();

        // min(4, 3); a cached spot window would price min(2, 3) and a cached TWAP window min(4, 1)
        assert_eq!((*oracle.fetch_prices(batch).at(0)).unwrap(), (3 * WAD_ONE).into(), "cached prices outlived clear");
    }

    // The oracle token's price in every quote token: `spot_price` over the spot window and `twap_price` over the
    // stored TWAP duration
    fn set_oracle_token_prices(
        mock_ekubo: IMockEkuboOracleExtensionDispatcher,
        oracle_token: ContractAddress,
        quote_tokens: Span<ContractAddress>,
        spot_price: u128,
        twap_price: u128,
    ) {
        let spot: Wad = (spot_price * WAD_ONE).into();
        let twap: Wad = (twap_price * WAD_ONE).into();
        ekubo_utils::set_wad_prices_for_period(
            mock_ekubo, oracle_token, quote_tokens, array![spot, spot, spot].span(), SPOT_TWAP_DURATION,
        );
        ekubo_utils::set_wad_prices_for_period(
            mock_ekubo, oracle_token, quote_tokens, array![twap, twap, twap].span(), ekubo_utils::EKUBO_TWAP_DURATION,
        );
    }
}
