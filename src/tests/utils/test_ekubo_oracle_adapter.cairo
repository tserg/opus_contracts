mod test_ekubo_oracle_adapter {
    use core::num::traits::Zero;
    use opus::constants;
    use opus::mock::mock_ekubo_oracle_extension::{
        IMockEkuboOracleExtensionDispatcher, set_next_ekubo_prices, set_next_ekubo_prices_for_period,
    };
    use opus::tests::common;
    use opus::tests::utils::mock_ekubo_oracle_adapter::mock_ekubo_oracle_adapter;
    use opus::utils::ekubo_oracle_adapter::ekubo_oracle_adapter_component::{
        EkuboOracleAdapterHelpers, MIN_TWAP_DURATION, SPOT_TWAP_DURATION,
    };
    use opus::utils::math::convert_ekubo_oracle_price_to_wad;
    use snforge_std::{ContractClass, EventSpyTrait, spy_events};
    use starknet::ContractAddress;
    use wadray::{WAD_DECIMALS, WAD_ONE, Wad};

    fn state() -> mock_ekubo_oracle_adapter::ContractState {
        mock_ekubo_oracle_adapter::contract_state_for_testing()
    }

    fn invalid_token(token_class: Option<ContractClass>) -> ContractAddress {
        common::deploy_token('Invalid', 'INV', (WAD_DECIMALS + 1).into(), WAD_ONE.into(), common::ADMIN, token_class)
    }

    #[test]
    fn test_set_oracle_extension() {
        let mut state = state();

        let mock_ekubo = common::mock_ekubo_oracle_extension_deploy(Option::None);
        state.ekubo_oracle_adapter.set_oracle_extension(mock_ekubo.contract_address);

        assert_eq!(
            state.ekubo_oracle_adapter.get_oracle_extension().contract_address,
            mock_ekubo.contract_address,
            "wrong extension addr",
        );
    }

    #[test]
    #[should_panic(expected: 'EOC: Zero address for extension')]
    fn test_set_oracle_extension_zero_address() {
        let mut state = state();

        state.ekubo_oracle_adapter.set_oracle_extension(Zero::zero());
    }

    #[test]
    fn test_set_quote_tokens() {
        let mut state = state();

        let quote_tokens = common::quote_tokens(Option::None);

        let mut spy = spy_events();

        state.ekubo_oracle_adapter.set_quote_tokens(quote_tokens);

        let events = spy.get_events();

        assert_eq!(events.events.len(), 1, "wrong number of events");

        let (_, event) = events.events.at(0);
        assert_eq!(event.keys[1], @selector!("QuoteTokensUpdated"), "wrong event name");
        assert_eq!(*event.data[0], 3, "wrong span length in event");
        assert_eq!(*event.data[1], (*quote_tokens[0]).into(), "wrong token in event #1");
        assert_eq!(*event.data[2], constants::DAI_DECIMALS.into(), "wrong decimals in event #1");
        assert_eq!(*event.data[3], (*quote_tokens[1]).into(), "wrong token in event #2");
        assert_eq!(*event.data[4], constants::USDC_DECIMALS.into(), "wrong decimals in event #2");
        assert_eq!(*event.data[5], (*quote_tokens[2]).into(), "wrong token in event #3");
        assert_eq!(*event.data[6], constants::USDT_DECIMALS.into(), "wrong decimals in event #3");
    }

    #[test]
    #[should_panic(expected: 'EOC: Not 3 quote tokens')]
    fn test_set_quote_tokens_too_few_tokens() {
        let mut state = state();

        let quote_tokens = common::quote_tokens(Option::None);
        let quote_tokens: Span<ContractAddress> = array![*quote_tokens[0], *quote_tokens[1]].span();
        state.ekubo_oracle_adapter.set_quote_tokens(quote_tokens);
    }

    #[test]
    #[should_panic(expected: 'EOC: Not 3 quote tokens')]
    fn test_set_quote_tokens_too_many_tokens() {
        let mut state = state();

        let token_class = common::declare_token();
        let quote_tokens = common::quote_tokens(Option::Some(token_class));
        let invalid_token: ContractAddress = invalid_token(Option::Some(token_class));
        let quote_tokens: Span<ContractAddress> = array![
            *quote_tokens[0], *quote_tokens[1], *quote_tokens[2], invalid_token,
        ]
            .span();
        state.ekubo_oracle_adapter.set_quote_tokens(quote_tokens);
    }

    #[test]
    #[should_panic(expected: 'EOC: Too many decimals')]
    fn test_set_quote_tokens_too_many_decimals() {
        let mut state = state();

        let token_class = common::declare_token();
        let quote_tokens = common::quote_tokens(Option::Some(token_class));

        let invalid_token: ContractAddress = invalid_token(Option::Some(token_class));
        let quote_tokens: Span<ContractAddress> = array![*quote_tokens[0], *quote_tokens[1], invalid_token].span();
        state.ekubo_oracle_adapter.set_quote_tokens(quote_tokens);
    }

    #[test]
    fn test_set_twap_duration_pass() {
        let mut state = state();

        let mut spy = spy_events();

        let twap_duration: u64 = MIN_TWAP_DURATION;
        state.ekubo_oracle_adapter.set_twap_duration(twap_duration);

        let events = spy.get_events();

        assert_eq!(events.events.len(), 1, "wrong number of events");

        let (_, event) = events.events.at(0);
        assert_eq!(event.keys[1], @selector!("TwapDurationUpdated"), "wrong event name");
        assert_eq!(*event.data[0], 0, "wrong old duration in event");
        assert_eq!(*event.data[1], twap_duration.into(), "wrong new duration in event");
    }

    #[test]
    #[should_panic(expected: 'EOC: TWAP duration too low')]
    fn test_set_twap_duration_zero_fail() {
        let mut state = state();

        state.ekubo_oracle_adapter.set_twap_duration(MIN_TWAP_DURATION - 1);
    }

    #[test]
    fn test_get_quotes() {
        let mut state = state();

        let mock_ekubo = common::mock_ekubo_oracle_extension_deploy(Option::None);
        state.ekubo_oracle_adapter.set_oracle_extension(mock_ekubo.contract_address);

        let token_class = common::declare_token();
        let quote_tokens = common::quote_tokens(Option::Some(token_class));
        state.ekubo_oracle_adapter.set_quote_tokens(quote_tokens);

        let eth = common::eth_token_deploy(Option::Some(token_class));

        // Use real values to ensure correctness
        let eth_dai_x128_price: u256 = 1136300885434234067297094194169939045041922;
        let eth_usdc_x128_price: u256 = 1135036808904793908619842566045;
        let eth_usdt_x128_price: u256 = 1134582885198987280493503591381;
        let prices = array![eth_dai_x128_price, eth_usdc_x128_price, eth_usdt_x128_price].span();

        set_next_ekubo_prices(mock_ekubo, eth, quote_tokens, prices);

        let exact_eth_dai_price: Wad = convert_ekubo_oracle_price_to_wad(
            eth_dai_x128_price, WAD_DECIMALS, constants::DAI_DECIMALS,
        );
        let exact_eth_usdc_price: Wad = convert_ekubo_oracle_price_to_wad(
            eth_usdc_x128_price, WAD_DECIMALS, constants::USDC_DECIMALS,
        );
        let exact_eth_usdt_price: Wad = convert_ekubo_oracle_price_to_wad(
            eth_usdt_x128_price, WAD_DECIMALS, constants::USDT_DECIMALS,
        );
        let expected_eth_quotes: Span<Wad> = array![exact_eth_dai_price, exact_eth_usdc_price, exact_eth_usdt_price]
            .span();
        assert_eq!(state.ekubo_oracle_adapter.get_quotes(eth), expected_eth_quotes, "wrong quotes #1");

        let wbtc = common::wbtc_token_deploy(Option::Some(token_class));

        // Use real values to ensure correctness
        let wbtc_dai_x128_price: u256 = 318614252893849538883488508055166997992904971664081878;
        let wbtc_usdc_x128_price: u256 = 318205074905452844409073501798802864775508;
        let wbtc_usdt_x128_price: u256 = 317746236343423991390061019847542458957558;
        let prices = array![wbtc_dai_x128_price, wbtc_usdc_x128_price, wbtc_usdt_x128_price].span();

        set_next_ekubo_prices(mock_ekubo, wbtc, quote_tokens, prices);

        let exact_wbtc_dai_price: Wad = convert_ekubo_oracle_price_to_wad(
            wbtc_dai_x128_price, constants::WBTC_DECIMALS, constants::DAI_DECIMALS,
        );
        let exact_wbtc_usdc_price: Wad = convert_ekubo_oracle_price_to_wad(
            wbtc_usdc_x128_price, constants::WBTC_DECIMALS, constants::USDC_DECIMALS,
        );
        let exact_wbtc_usdt_price: Wad = convert_ekubo_oracle_price_to_wad(
            wbtc_usdt_x128_price, constants::WBTC_DECIMALS, constants::USDT_DECIMALS,
        );
        let expected_wbtc_quotes: Span<Wad> = array![exact_wbtc_dai_price, exact_wbtc_usdc_price, exact_wbtc_usdt_price]
            .span();
        assert_eq!(state.ekubo_oracle_adapter.get_quotes(wbtc), expected_wbtc_quotes, "wrong quotes #2");
    }

    const LONG_TWAP_DURATION: u64 = 6 * 60 * 60;

    // Real ETH/stable x128 prices, all converting to ~3333 wad
    const ETH_DAI_X128: u256 = 1136300885434234067297094194169939045041922;
    const ETH_USDC_X128: u256 = 1135036808904793908619842566045;
    const ETH_USDT_X128: u256 = 1134582885198987280493503591381;

    // Deploys the mock extension and configures the adapter with quote tokens and
    // `LONG_TWAP_DURATION` as the stored TWAP duration; returns the fixtures
    fn pessimistic_setup(
        ref state: mock_ekubo_oracle_adapter::ContractState,
    ) -> (IMockEkuboOracleExtensionDispatcher, Span<ContractAddress>, ContractAddress) {
        let mock_ekubo = common::mock_ekubo_oracle_extension_deploy(Option::None);
        state.ekubo_oracle_adapter.set_oracle_extension(mock_ekubo.contract_address);

        let token_class = common::declare_token();
        let quote_tokens = common::quote_tokens(Option::Some(token_class));
        state.ekubo_oracle_adapter.set_quote_tokens(quote_tokens);
        state.ekubo_oracle_adapter.set_twap_duration(LONG_TWAP_DURATION);

        let eth = common::eth_token_deploy(Option::Some(token_class));

        (mock_ekubo, quote_tokens, eth)
    }

    fn converted(x128_price: u256, quote_decimals: u8) -> Wad {
        convert_ekubo_oracle_price_to_wad(x128_price, WAD_DECIMALS, quote_decimals)
    }

    #[test]
    fn test_get_quotes_for_duration() {
        let mut state = state();
        let (mock_ekubo, quote_tokens, eth) = pessimistic_setup(ref state);

        // Different prices per period: spot (60s) prices are double the long TWAP prices
        let spot_prices = array![2 * ETH_DAI_X128, 2 * ETH_USDC_X128, 2 * ETH_USDT_X128].span();
        let long_prices = array![ETH_DAI_X128, ETH_USDC_X128, ETH_USDT_X128].span();
        set_next_ekubo_prices_for_period(mock_ekubo, eth, quote_tokens, spot_prices, SPOT_TWAP_DURATION);
        set_next_ekubo_prices_for_period(mock_ekubo, eth, quote_tokens, long_prices, LONG_TWAP_DURATION);

        let expected_spot: Span<Wad> = array![
            converted(2 * ETH_DAI_X128, constants::DAI_DECIMALS),
            converted(2 * ETH_USDC_X128, constants::USDC_DECIMALS),
            converted(2 * ETH_USDT_X128, constants::USDT_DECIMALS),
        ]
            .span();
        let expected_long: Span<Wad> = array![
            converted(ETH_DAI_X128, constants::DAI_DECIMALS),
            converted(ETH_USDC_X128, constants::USDC_DECIMALS),
            converted(ETH_USDT_X128, constants::USDT_DECIMALS),
        ]
            .span();

        assert_eq!(
            state.ekubo_oracle_adapter.get_quotes_for_duration(eth, SPOT_TWAP_DURATION),
            expected_spot,
            "wrong spot quotes",
        );
        assert_eq!(
            state.ekubo_oracle_adapter.get_quotes_for_duration(eth, LONG_TWAP_DURATION),
            expected_long,
            "wrong long quotes",
        );
        // `get_quotes` uses the stored TWAP duration
        assert_eq!(state.ekubo_oracle_adapter.get_quotes(eth), expected_long, "wrong stored duration quotes");
    }

    #[test]
    fn test_get_pessimistic_median_quote() {
        let mut state = state();
        let (mock_ekubo, quote_tokens, eth) = pessimistic_setup(ref state);

        // Medians are taken per duration, then the min of the two medians:
        // spot quotes: DAI 10x (~33333), USDC 3x (~10000), USDT 6x (~20000) -> median = USDT 6x
        // long quotes: DAI 1x (~3333), USDC 4x (~13333), USDT 5x (~16666)  -> median = USDC 4x
        // min(spot median ~20000, long median ~13333) = the USDC 4x long quote.
        // (The retired per-token-min construction would have returned the USDC 3x spot quote:
        // mins {1x, 3x, 5x} -> median 3x — this fixture discriminates the two algorithms,
        // and shows the two medians may come from different quote tokens.)
        let spot_prices = array![10 * ETH_DAI_X128, 3 * ETH_USDC_X128, 6 * ETH_USDT_X128].span();
        let long_prices = array![ETH_DAI_X128, 4 * ETH_USDC_X128, 5 * ETH_USDT_X128].span();
        set_next_ekubo_prices_for_period(mock_ekubo, eth, quote_tokens, spot_prices, SPOT_TWAP_DURATION);
        set_next_ekubo_prices_for_period(mock_ekubo, eth, quote_tokens, long_prices, LONG_TWAP_DURATION);

        let expected: Wad = converted(4 * ETH_USDC_X128, constants::USDC_DECIMALS);
        assert_eq!(state.ekubo_oracle_adapter.get_pessimistic_median_quote(eth), expected, "wrong median");
    }

    #[test]
    fn test_get_pessimistic_median_quote_zero_leg() {
        let mut state = state();
        let (mock_ekubo, quote_tokens, eth) = pessimistic_setup(ref state);

        // DAI left unset (zero for both durations): each duration's median is
        // median(0, a, b) = min(a, b) = the USDC quote (~3333) for both durations
        let usdc_usdt: Span<ContractAddress> = array![*quote_tokens[1], *quote_tokens[2]].span();
        let spot_prices = array![ETH_USDC_X128, 2 * ETH_USDT_X128].span();
        set_next_ekubo_prices_for_period(mock_ekubo, eth, usdc_usdt, spot_prices, SPOT_TWAP_DURATION);
        set_next_ekubo_prices_for_period(mock_ekubo, eth, usdc_usdt, spot_prices, LONG_TWAP_DURATION);

        let expected: Wad = converted(ETH_USDC_X128, constants::USDC_DECIMALS);
        assert_eq!(state.ekubo_oracle_adapter.get_pessimistic_median_quote(eth), expected, "wrong zero-leg median");
    }

    // Dead pairs in different durations do not compound: a missing spot quote only dents
    // the spot median and a missing long quote only dents the long median (under the
    // retired per-token-min construction, two token mins would have zeroed out here,
    // zeroing the result and erroring the caller)
    #[test]
    fn test_get_pessimistic_median_quote_cross_zero_legs() {
        let mut state = state();
        let (mock_ekubo, quote_tokens, eth) = pessimistic_setup(ref state);

        // spot: DAI unset, USDC 2x (~6666), USDT 3x (~10000) -> median = min = USDC 2x
        // long: DAI 4x (~13333), USDC unset, USDT 5x (~16666) -> median = min = DAI 4x
        // min(~6666, ~13333) = the USDC 2x spot quote
        let usdc_usdt: Span<ContractAddress> = array![*quote_tokens[1], *quote_tokens[2]].span();
        let dai_usdt: Span<ContractAddress> = array![*quote_tokens[0], *quote_tokens[2]].span();
        set_next_ekubo_prices_for_period(
            mock_ekubo, eth, usdc_usdt, array![2 * ETH_USDC_X128, 3 * ETH_USDT_X128].span(), SPOT_TWAP_DURATION,
        );
        set_next_ekubo_prices_for_period(
            mock_ekubo, eth, dai_usdt, array![4 * ETH_DAI_X128, 5 * ETH_USDT_X128].span(), LONG_TWAP_DURATION,
        );

        let expected: Wad = converted(2 * ETH_USDC_X128, constants::USDC_DECIMALS);
        assert_eq!(state.ekubo_oracle_adapter.get_pessimistic_median_quote(eth), expected, "wrong cross-zero median");
    }

    #[test]
    fn test_get_pessimistic_median_quote_all_zero() {
        let mut state = state();
        let (_, _, eth) = pessimistic_setup(ref state);

        assert_eq!(state.ekubo_oracle_adapter.get_pessimistic_median_quote(eth), Zero::zero(), "wrong empty median");
    }
}
