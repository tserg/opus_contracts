mod test_ekubo_oracle_adapter {
    use core::num::traits::Zero;
    use opus::constants;
    use opus::external::ekubo::ekubo::SPOT_TWAP_DURATION;
    use opus::mock::mock_ekubo_oracle_extension::{
        IMockEkuboOracleExtensionDispatcher, IMockEkuboOracleExtensionDispatcherTrait,
    };
    use opus::tests::common;
    use opus::tests::external::utils::ekubo_utils;
    use opus::tests::utils::mock_ekubo_oracle_adapter::mock_ekubo_oracle_adapter;
    use opus::types::AssetInfo;
    use opus::utils::ekubo_oracle_adapter::ekubo_oracle_adapter_component::{
        EkuboOracleAdapterHelpers, MIN_TWAP_DURATION,
    };
    use opus::utils::math::convert_ekubo_oracle_price_to_wad;
    use snforge_std::{ContractClass, EventSpyTrait, spy_events, start_cheat_block_timestamp_global};
    use starknet::{ContractAddress, get_block_timestamp};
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

        let mock_ekubo = ekubo_utils::mock_extension_deploy(Option::None, Option::None, array![].span());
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
    #[should_panic(expected: 'EOC: Zero oracle token')]
    fn test_set_oracle_extension_zero_oracle_token() {
        let mut state = state();

        let mock_ekubo = common::mock_ekubo_oracle_extension_deploy(Option::None, Zero::zero());
        state.ekubo_oracle_adapter.set_oracle_extension(mock_ekubo.contract_address);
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

        let token_class = common::declare_token();
        let quote_tokens = common::quote_tokens(Option::Some(token_class));
        let mock_ekubo = ekubo_utils::mock_extension_deploy(Option::None, Option::Some(token_class), quote_tokens);
        state.ekubo_oracle_adapter.set_oracle_extension(mock_ekubo.contract_address);
        state.ekubo_oracle_adapter.set_quote_tokens(quote_tokens);

        let eth = common::eth_token_deploy(Option::Some(token_class));

        // Use real values to ensure correctness
        let eth_dai_x128_price: u256 = 1136300885434234067297094194169939045041922;
        let eth_usdc_x128_price: u256 = 1135036808904793908619842566045;
        let eth_usdt_x128_price: u256 = 1134582885198987280493503591381;
        let prices = array![eth_dai_x128_price, eth_usdc_x128_price, eth_usdt_x128_price].span();

        ekubo_utils::set_x128_quotes(mock_ekubo, eth, quote_tokens, prices);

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

        ekubo_utils::set_x128_quotes(mock_ekubo, wbtc, quote_tokens, prices);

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
    const OTHER_TWAP_DURATION: u64 = 2 * 60 * 60;

    // Real ETH/stable x128 prices, all converting to ~3333 wad
    const ETH_DAI_X128: u256 = 1136300885434234067297094194169939045041922;
    const ETH_USDC_X128: u256 = 1135036808904793908619842566045;
    const ETH_USDT_X128: u256 = 1134582885198987280493503591381;

    // Deploys the mock extension and configures the adapter with quote tokens and `LONG_TWAP_DURATION` as the
    // stored TWAP duration, then moves the clock off zero, where the empty cache entry would read as cached; returns
    // the fixtures
    fn pessimistic_setup(
        ref state: mock_ekubo_oracle_adapter::ContractState,
    ) -> (IMockEkuboOracleExtensionDispatcher, Span<ContractAddress>, ContractAddress) {
        let token_class = common::declare_token();
        let quote_tokens = common::quote_tokens(Option::Some(token_class));
        let mock_ekubo = ekubo_utils::mock_extension_deploy(Option::None, Option::Some(token_class), quote_tokens);
        state.ekubo_oracle_adapter.set_oracle_extension(mock_ekubo.contract_address);
        state.ekubo_oracle_adapter.set_quote_tokens(quote_tokens);
        state.ekubo_oracle_adapter.set_twap_duration(LONG_TWAP_DURATION);

        let eth = common::eth_token_deploy(Option::Some(token_class));
        start_cheat_block_timestamp_global(get_block_timestamp() + 1);

        (mock_ekubo, quote_tokens, eth)
    }

    fn converted(x128_price: u256, quote_decimals: u8) -> Wad {
        convert_ekubo_oracle_price_to_wad(x128_price, WAD_DECIMALS, quote_decimals)
    }

    // ETH's quotes when it is worth exactly one oracle token and the oracle token `multiple` times the real
    // ETH/stable prices
    fn expected_quotes(multiple: u256) -> (Wad, Wad, Wad) {
        (
            converted(multiple * ETH_DAI_X128, constants::DAI_DECIMALS),
            converted(multiple * ETH_USDC_X128, constants::USDC_DECIMALS),
            converted(multiple * ETH_USDT_X128, constants::USDT_DECIMALS),
        )
    }

    // Makes ETH worth exactly one oracle token, and the oracle token `multiple` times the real ETH/stable prices,
    // over the last `duration` seconds
    fn set_oracle_token_prices(
        mock_ekubo: IMockEkuboOracleExtensionDispatcher,
        eth: ContractAddress,
        quote_tokens: Span<ContractAddress>,
        multiple: u256,
        duration: u64,
    ) {
        let legs = array![multiple * ETH_DAI_X128, multiple * ETH_USDC_X128, multiple * ETH_USDT_X128];
        ekubo_utils::set_x128_quotes_for_period(mock_ekubo, eth, quote_tokens, legs.span(), duration);
    }

    // As `set_oracle_token_prices`, over the spot window and over `LONG_TWAP_DURATION`
    fn set_spot_and_twap_oracle_token_prices(
        mock_ekubo: IMockEkuboOracleExtensionDispatcher,
        eth: ContractAddress,
        quote_tokens: Span<ContractAddress>,
        spot_multiple: u256,
        twap_multiple: u256,
    ) {
        set_oracle_token_prices(mock_ekubo, eth, quote_tokens, spot_multiple, SPOT_TWAP_DURATION);
        set_oracle_token_prices(mock_ekubo, eth, quote_tokens, twap_multiple, LONG_TWAP_DURATION);
    }

    // ETH's quotes over the spot window and over `twap_duration`, from a one-asset batch
    fn fetch_quotes(
        ref state: mock_ekubo_oracle_adapter::ContractState, eth: ContractAddress, twap_duration: u64,
    ) -> ((Wad, Wad, Wad), (Wad, Wad, Wad)) {
        let quotes_per_asset: Span<Span<(Wad, Wad, Wad)>> = state
            .ekubo_oracle_adapter
            .get_quotes_for_durations(
                array![AssetInfo { address: eth, decimals: 18 }].span(),
                array![SPOT_TWAP_DURATION, twap_duration].span(),
            );
        let quotes_per_duration: Span<(Wad, Wad, Wad)> = *quotes_per_asset.at(0);

        (*quotes_per_duration.at(0), *quotes_per_duration.at(1))
    }

    #[test]
    fn test_get_quotes_for_durations() {
        let mut state = state();
        let (mock_ekubo, quote_tokens, eth) = pessimistic_setup(ref state);

        // The TWAP quotes are the real ETH/stable prices. Over the spot window ETH is worth two oracle tokens and
        // each oracle token three times as many quote tokens, so each spot quote is six times its TWAP quote only if
        // both legs are read per duration
        set_spot_and_twap_oracle_token_prices(mock_ekubo, eth, quote_tokens, 3, 1);
        mock_ekubo
            .next_get_price_x128_over_last_for_period(
                eth, ekubo_utils::oracle_token(mock_ekubo), SPOT_TWAP_DURATION, 2 * ekubo_utils::TWO_POW_128,
            );

        assert_eq!(
            fetch_quotes(ref state, eth, LONG_TWAP_DURATION), (expected_quotes(6), expected_quotes(1)), "wrong quotes",
        );
        // `get_quotes` reads the stored TWAP duration alone
        let (first, second, third): (Wad, Wad, Wad) = expected_quotes(1);
        assert_eq!(
            state.ekubo_oracle_adapter.get_quotes(eth),
            array![first, second, third].span(),
            "wrong stored duration quotes",
        );
    }

    // The extension returns the same prices throughout a timestamp, so the batches after a reading batch take the
    // oracle token's prices cached by it
    #[test]
    fn test_get_quotes_for_durations_takes_cached_oracle_token_prices() {
        let mut state = state();
        let (mock_ekubo, quote_tokens, eth) = pessimistic_setup(ref state);

        // distinct prices per duration, so a batch taking one duration's cached prices for another would show
        set_spot_and_twap_oracle_token_prices(mock_ekubo, eth, quote_tokens, 2, 1);
        assert_eq!(
            fetch_quotes(ref state, eth, LONG_TWAP_DURATION),
            (expected_quotes(2), expected_quotes(1)),
            "wrong reading batch",
        );

        // a change the extension cannot make within a timestamp: every later batch takes the cached prices instead
        // of reading it
        set_spot_and_twap_oracle_token_prices(mock_ekubo, eth, quote_tokens, 4, 3);
        assert_eq!(
            fetch_quotes(ref state, eth, LONG_TWAP_DURATION),
            (expected_quotes(2), expected_quotes(1)),
            "cached prices not taken",
        );
        assert_eq!(
            fetch_quotes(ref state, eth, LONG_TWAP_DURATION),
            (expected_quotes(2), expected_quotes(1)),
            "cached prices taken once",
        );
    }

    #[test]
    fn test_clear_cached_oracle_token_prices() {
        let mut state = state();
        let (mock_ekubo, quote_tokens, eth) = pessimistic_setup(ref state);
        set_spot_and_twap_oracle_token_prices(mock_ekubo, eth, quote_tokens, 2, 1);
        fetch_quotes(ref state, eth, LONG_TWAP_DURATION);

        set_spot_and_twap_oracle_token_prices(mock_ekubo, eth, quote_tokens, 4, 3);
        state
            .ekubo_oracle_adapter
            .clear_cached_oracle_token_prices(array![SPOT_TWAP_DURATION, LONG_TWAP_DURATION].span());
        assert_eq!(
            fetch_quotes(ref state, eth, LONG_TWAP_DURATION),
            (expected_quotes(4), expected_quotes(3)),
            "cleared prices taken",
        );
    }

    #[test]
    fn test_get_quotes_for_durations_ignores_oracle_token_prices_cached_at_earlier_timestamp() {
        let mut state = state();
        let (mock_ekubo, quote_tokens, eth) = pessimistic_setup(ref state);
        set_spot_and_twap_oracle_token_prices(mock_ekubo, eth, quote_tokens, 2, 1);
        fetch_quotes(ref state, eth, LONG_TWAP_DURATION);

        set_spot_and_twap_oracle_token_prices(mock_ekubo, eth, quote_tokens, 4, 3);
        start_cheat_block_timestamp_global(get_block_timestamp() + 1);
        assert_eq!(
            fetch_quotes(ref state, eth, LONG_TWAP_DURATION),
            (expected_quotes(4), expected_quotes(3)),
            "earlier cached prices taken",
        );
    }

    // Cached prices are matched per duration: a batch at another TWAP duration takes the spot window's cached
    // prices and reads its own, so a TWAP duration change needs no invalidation
    #[test]
    fn test_get_quotes_for_durations_caches_oracle_token_prices_per_duration() {
        let mut state = state();
        let (mock_ekubo, quote_tokens, eth) = pessimistic_setup(ref state);
        set_spot_and_twap_oracle_token_prices(mock_ekubo, eth, quote_tokens, 2, 1);
        fetch_quotes(ref state, eth, LONG_TWAP_DURATION);

        set_oracle_token_prices(mock_ekubo, eth, quote_tokens, 4, SPOT_TWAP_DURATION);
        set_oracle_token_prices(mock_ekubo, eth, quote_tokens, 5, OTHER_TWAP_DURATION);
        assert_eq!(
            fetch_quotes(ref state, eth, OTHER_TWAP_DURATION), (expected_quotes(2), expected_quotes(5)), "wrong quotes",
        );
    }
}
