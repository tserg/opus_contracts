mod test_ekubo_oracle_adapter {
    use core::num::traits::Zero;
    use opus::constants;
    use opus::external::ekubo::ekubo::SPOT_TWAP_DURATION;
    use opus::interfaces::IERC20::{IERC20Dispatcher, IERC20DispatcherTrait};
    use opus::mock::mock_ekubo_core::{IMockEkuboCoreDispatcher, IMockEkuboCoreDispatcherTrait};
    use opus::mock::mock_ekubo_oracle_extension::{
        IMockEkuboOracleExtensionDispatcher, IMockEkuboOracleExtensionDispatcherTrait,
    };
    use opus::tests::common;
    use opus::tests::external::utils::ekubo_utils;
    use opus::tests::utils::mock_ekubo_oracle_adapter::mock_ekubo_oracle_adapter;
    use opus::types::AssetInfo;
    use opus::utils::ekubo_oracle_adapter::ekubo_oracle_adapter_component::{
        EkuboOracleAdapterHelpers, MIN_TWAP_DURATION, oracle_pool_key,
    };
    use opus::utils::math::{checked_convert_ekubo_oracle_price_to_wad, median_of_three};
    use snforge_std::{
        ContractClass, EventSpy, EventSpyTrait, spy_events, start_cheat_block_timestamp_global,
        start_cheat_caller_address, stop_cheat_caller_address, test_address,
    };
    use starknet::{ContractAddress, get_block_timestamp};
    use wadray::{WAD_DECIMALS, WAD_ONE, Wad};

    fn state() -> mock_ekubo_oracle_adapter::ContractState {
        mock_ekubo_oracle_adapter::contract_state_for_testing()
    }

    fn invalid_token(token_class: Option<ContractClass>) -> ContractAddress {
        common::deploy_token('Invalid', 'INV', (WAD_DECIMALS + 1).into(), WAD_ONE.into(), common::ADMIN, token_class)
    }

    // Wires `state` to a mock extension whose oracle token is worth one of each of `quote_tokens`, and to a mock Ekubo
    // Core in which their oracle pools hold liquidity: what `set_quote_tokens` probes
    fn wire(
        ref state: mock_ekubo_oracle_adapter::ContractState,
        token_class: Option<ContractClass>,
        quote_tokens: Span<ContractAddress>,
    ) -> (IMockEkuboOracleExtensionDispatcher, IMockEkuboCoreDispatcher) {
        let mock_ekubo = ekubo_utils::mock_extension_deploy(Option::None, token_class, quote_tokens);
        let mock_core = ekubo_utils::mock_core_deploy(mock_ekubo, quote_tokens);
        state.ekubo_oracle_adapter.set_oracle_extension(mock_ekubo.contract_address);
        state.ekubo_oracle_adapter.set_ekubo_core(mock_core.contract_address);

        (mock_ekubo, mock_core)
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
        wire(ref state, Option::None, quote_tokens);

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
        wire(ref state, Option::Some(token_class), quote_tokens);

        let invalid_token: ContractAddress = invalid_token(Option::Some(token_class));
        let quote_tokens: Span<ContractAddress> = array![*quote_tokens[0], *quote_tokens[1], invalid_token].span();
        state.ekubo_oracle_adapter.set_quote_tokens(quote_tokens);
    }

    #[test]
    #[should_panic(expected: 'EOC: Repeated quote token')]
    fn test_set_quote_tokens_repeated_token_fail() {
        let mut state = state();

        let quote_tokens = common::quote_tokens(Option::None);
        wire(ref state, Option::None, quote_tokens);
        let quote_tokens: Span<ContractAddress> = array![*quote_tokens[0], *quote_tokens[1], *quote_tokens[0]].span();
        state.ekubo_oracle_adapter.set_quote_tokens(quote_tokens);
    }

    // An oracle pool without liquidity keeps a tick that anyone can move for free
    #[test]
    #[should_panic(expected: 'EOC: Empty quote pool')]
    fn test_set_quote_tokens_empty_pool_fail() {
        let mut state = state();

        let quote_tokens = common::quote_tokens(Option::None);
        let (mock_ekubo, mock_core) = wire(ref state, Option::None, quote_tokens);
        let oracle_token: ContractAddress = ekubo_utils::oracle_token(mock_ekubo);
        mock_core.set_pool_liquidity(oracle_pool_key(mock_ekubo.contract_address, oracle_token, *quote_tokens[1]), 0);
        state.ekubo_oracle_adapter.set_quote_tokens(quote_tokens);
    }

    // Each leg is read over the configured TWAP window, which a leg without a price there fails
    #[test]
    #[should_panic(expected: 'EOC: Quote leg unavailable')]
    fn test_set_quote_tokens_unavailable_leg_fail() {
        let mut state = state();

        let quote_tokens = common::quote_tokens(Option::None);
        let (mock_ekubo, _) = wire(ref state, Option::None, quote_tokens);
        state.ekubo_oracle_adapter.set_twap_duration(LONG_TWAP_DURATION);
        let oracle_token: ContractAddress = ekubo_utils::oracle_token(mock_ekubo);
        mock_ekubo.next_get_price_x128_over_last_for_period(oracle_token, *quote_tokens[2], LONG_TWAP_DURATION, 0);
        state.ekubo_oracle_adapter.set_quote_tokens(quote_tokens);
    }

    // The oracle token is worth exactly one of itself, so it needs no pool to be a quote token
    #[test]
    fn test_set_quote_tokens_oracle_token_needs_no_pool() {
        let mut state = state();

        let quote_tokens = common::quote_tokens(Option::None);
        let (mock_ekubo, _) = wire(ref state, Option::None, quote_tokens);
        let oracle_token: ContractAddress = ekubo_utils::oracle_token(mock_ekubo);
        state.ekubo_oracle_adapter.set_quote_tokens(array![*quote_tokens[0], *quote_tokens[1], oracle_token].span());

        assert_eq!((*state.ekubo_oracle_adapter.get_quote_tokens()[2]).address, oracle_token, "oracle token not set");
    }

    #[test]
    #[should_panic(expected: 'EOC: Zero address for core')]
    fn test_set_ekubo_core_zero_address() {
        let mut state = state();

        state.ekubo_oracle_adapter.set_ekubo_core(Zero::zero());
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
        let (mock_ekubo, _) = wire(ref state, Option::Some(token_class), quote_tokens);
        state.ekubo_oracle_adapter.set_quote_tokens(quote_tokens);

        let eth = common::eth_token_deploy(Option::Some(token_class));

        // Use real values to ensure correctness
        let eth_dai_x128_price: u256 = 1136300885434234067297094194169939045041922;
        let eth_usdc_x128_price: u256 = 1135036808904793908619842566045;
        let eth_usdt_x128_price: u256 = 1134582885198987280493503591381;
        let prices = array![eth_dai_x128_price, eth_usdc_x128_price, eth_usdt_x128_price].span();

        ekubo_utils::set_x128_quotes(mock_ekubo, eth, quote_tokens, prices);

        let exact_eth_dai_price: Wad = checked_convert_ekubo_oracle_price_to_wad(
            eth_dai_x128_price, WAD_DECIMALS, constants::DAI_DECIMALS,
        )
            .unwrap();
        let exact_eth_usdc_price: Wad = checked_convert_ekubo_oracle_price_to_wad(
            eth_usdc_x128_price, WAD_DECIMALS, constants::USDC_DECIMALS,
        )
            .unwrap();
        let exact_eth_usdt_price: Wad = checked_convert_ekubo_oracle_price_to_wad(
            eth_usdt_x128_price, WAD_DECIMALS, constants::USDT_DECIMALS,
        )
            .unwrap();
        let expected_eth_quotes: Span<Wad> = array![exact_eth_dai_price, exact_eth_usdc_price, exact_eth_usdt_price]
            .span();
        assert_eq!(state.ekubo_oracle_adapter.get_quotes(eth), expected_eth_quotes, "wrong quotes #1");

        let wbtc = common::wbtc_token_deploy(Option::Some(token_class));

        // WBTC worth exactly 28 oracle tokens, through the same legs: each quote is 28 times ETH's, converted at
        // WBTC's 8 decimals. The legs stay those of an oracle token worth one ETH, which are a price
        let oracle_token: ContractAddress = ekubo_utils::oracle_token(mock_ekubo);
        let wbtc_oracle_token_ratio: u256 = 280000000000; // 28 * 10^18 oracle token units per 10^8 WBTC units
        mock_ekubo
            .next_get_price_x128_over_last(wbtc, oracle_token, wbtc_oracle_token_ratio * ekubo_utils::TWO_POW_128);

        let exact_wbtc_dai_price: Wad = checked_convert_ekubo_oracle_price_to_wad(
            wbtc_oracle_token_ratio * eth_dai_x128_price, constants::WBTC_DECIMALS, constants::DAI_DECIMALS,
        )
            .unwrap();
        let exact_wbtc_usdc_price: Wad = checked_convert_ekubo_oracle_price_to_wad(
            wbtc_oracle_token_ratio * eth_usdc_x128_price, constants::WBTC_DECIMALS, constants::USDC_DECIMALS,
        )
            .unwrap();
        let exact_wbtc_usdt_price: Wad = checked_convert_ekubo_oracle_price_to_wad(
            wbtc_oracle_token_ratio * eth_usdt_x128_price, constants::WBTC_DECIMALS, constants::USDT_DECIMALS,
        )
            .unwrap();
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
        let (mock_ekubo, _) = wire(ref state, Option::Some(token_class), quote_tokens);
        state.ekubo_oracle_adapter.set_quote_tokens(quote_tokens);
        state.ekubo_oracle_adapter.set_twap_duration(LONG_TWAP_DURATION);

        let eth = common::eth_token_deploy(Option::Some(token_class));
        start_cheat_block_timestamp_global(get_block_timestamp() + 1);

        (mock_ekubo, quote_tokens, eth)
    }

    fn converted(x128_price: u256, quote_decimals: u8) -> Wad {
        checked_convert_ekubo_oracle_price_to_wad(x128_price, WAD_DECIMALS, quote_decimals).unwrap()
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

    // ETH's median quote when it is worth exactly one oracle token and the oracle token `multiple` times the real
    // ETH/stable prices: its USDC quote, which lies between its DAI and USDT quotes
    fn expected_median_quote(multiple: u256) -> Wad {
        converted(multiple * ETH_USDC_X128, constants::USDC_DECIMALS)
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

    // ETH's median quotes over the spot window and over `twap_duration`, from a one-asset batch
    fn fetch_median_quotes(
        ref state: mock_ekubo_oracle_adapter::ContractState, eth: ContractAddress, twap_duration: u64,
    ) -> (Wad, Wad) {
        let median_quotes_per_asset: Span<Span<Wad>> = state
            .ekubo_oracle_adapter
            .get_median_quotes_for_durations(
                array![AssetInfo { address: eth, decimals: 18 }].span(),
                array![SPOT_TWAP_DURATION, twap_duration].span(),
            );
        let median_quotes: Span<Wad> = *median_quotes_per_asset.at(0);

        (*median_quotes.at(0), *median_quotes.at(1))
    }

    #[test]
    fn test_get_median_quotes_for_durations_reads_both_legs_per_duration() {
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
            fetch_median_quotes(ref state, eth, LONG_TWAP_DURATION),
            (expected_median_quote(6), expected_median_quote(1)),
            "wrong median quotes",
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
    // median oracle token prices cached by it
    #[test]
    fn test_get_median_quotes_for_durations_takes_cached_medians() {
        let mut state = state();
        let (mock_ekubo, quote_tokens, eth) = pessimistic_setup(ref state);

        // distinct prices per duration, so a batch taking one duration's cached median for another would show
        set_spot_and_twap_oracle_token_prices(mock_ekubo, eth, quote_tokens, 2, 1);
        assert_eq!(
            fetch_median_quotes(ref state, eth, LONG_TWAP_DURATION),
            (expected_median_quote(2), expected_median_quote(1)),
            "wrong reading batch",
        );

        // a change the extension cannot make within a timestamp: every later batch takes the cached medians instead
        // of reading it
        set_spot_and_twap_oracle_token_prices(mock_ekubo, eth, quote_tokens, 4, 3);
        assert_eq!(
            fetch_median_quotes(ref state, eth, LONG_TWAP_DURATION),
            (expected_median_quote(2), expected_median_quote(1)),
            "cached medians not taken",
        );
        assert_eq!(
            fetch_median_quotes(ref state, eth, LONG_TWAP_DURATION),
            (expected_median_quote(2), expected_median_quote(1)),
            "cached medians taken once",
        );
    }

    #[test]
    fn test_clear_oracle_token_prices() {
        let mut state = state();
        let (mock_ekubo, quote_tokens, eth) = pessimistic_setup(ref state);
        set_spot_and_twap_oracle_token_prices(mock_ekubo, eth, quote_tokens, 2, 1);
        fetch_median_quotes(ref state, eth, LONG_TWAP_DURATION);

        set_spot_and_twap_oracle_token_prices(mock_ekubo, eth, quote_tokens, 4, 3);
        state.ekubo_oracle_adapter.clear_oracle_token_prices(array![SPOT_TWAP_DURATION, LONG_TWAP_DURATION].span());
        assert_eq!(
            fetch_median_quotes(ref state, eth, LONG_TWAP_DURATION),
            (expected_median_quote(4), expected_median_quote(3)),
            "cleared medians taken",
        );
    }

    #[test]
    fn test_get_median_quotes_for_durations_ignores_medians_cached_at_earlier_timestamp() {
        let mut state = state();
        let (mock_ekubo, quote_tokens, eth) = pessimistic_setup(ref state);
        set_spot_and_twap_oracle_token_prices(mock_ekubo, eth, quote_tokens, 2, 1);
        fetch_median_quotes(ref state, eth, LONG_TWAP_DURATION);

        set_spot_and_twap_oracle_token_prices(mock_ekubo, eth, quote_tokens, 4, 3);
        start_cheat_block_timestamp_global(get_block_timestamp() + 1);
        assert_eq!(
            fetch_median_quotes(ref state, eth, LONG_TWAP_DURATION),
            (expected_median_quote(4), expected_median_quote(3)),
            "earlier cached medians taken",
        );
    }

    // Cached medians are matched per duration: a batch at another TWAP duration takes the spot window's cached median
    // and selects its own, so a TWAP duration change needs no invalidation
    #[test]
    fn test_get_median_quotes_for_durations_caches_medians_per_duration() {
        let mut state = state();
        let (mock_ekubo, quote_tokens, eth) = pessimistic_setup(ref state);
        set_spot_and_twap_oracle_token_prices(mock_ekubo, eth, quote_tokens, 2, 1);
        fetch_median_quotes(ref state, eth, LONG_TWAP_DURATION);

        set_oracle_token_prices(mock_ekubo, eth, quote_tokens, 4, SPOT_TWAP_DURATION);
        set_oracle_token_prices(mock_ekubo, eth, quote_tokens, 5, OTHER_TWAP_DURATION);
        assert_eq!(
            fetch_median_quotes(ref state, eth, OTHER_TWAP_DURATION),
            (expected_median_quote(2), expected_median_quote(5)),
            "wrong median quotes",
        );
    }

    // The oracle token's prices in the quote tokens in each of the six orders, one order per duration. DAI has 18
    // decimals and USDC and USDT 6, so the orders hold only once the prices are restated at equal decimals: compared
    // raw, DAI's price ranks highest in every order. A later batch takes every median back from the cache
    #[test]
    fn test_get_median_quotes_for_durations() {
        let mut state = state();
        let (mock_ekubo, quote_tokens, eth) = pessimistic_setup(ref state);

        // (duration, ETH's quotes in DAI, USDC and USDT, their median), in thousandths of a quote token: the quotes
        // lie within one quote token of each other, so a ranking that kept only whole quote tokens would tie them
        let orders: Span<(u64, (u128, u128, u128), u128)> = array![
            (60, (1000000, 1000001, 1000002), 1000001),
            (120, (2000000, 2000002, 2000001), 2000001),
            (180, (3000001, 3000000, 3000002), 3000001),
            (240, (4000001, 4000002, 4000000), 4000001),
            (300, (5000002, 5000000, 5000001), 5000001),
            (360, (6000002, 6000001, 6000000), 6000001),
        ]
            .span();

        let mut durations: Array<u64> = Default::default();
        let mut expected_medians: Array<Wad> = Default::default();
        for order in orders {
            let (duration, (dai, usdc, usdt), median): (u64, (u128, u128, u128), u128) = *order;
            let quotes: Span<Wad> = array![
                (dai * WAD_ONE / 1000).into(), (usdc * WAD_ONE / 1000).into(), (usdt * WAD_ONE / 1000).into(),
            ]
                .span();
            ekubo_utils::set_wad_prices_for_period(mock_ekubo, eth, quote_tokens, quotes, duration);

            durations.append(duration);
            expected_medians.append((median * WAD_ONE / 1000).into());
        }

        let assets: Span<AssetInfo> = array![AssetInfo { address: eth, decimals: 18 }].span();
        let median_quotes_per_asset: Span<Span<Wad>> = state
            .ekubo_oracle_adapter
            .get_median_quotes_for_durations(assets, durations.span());
        assert_eq!(*median_quotes_per_asset.at(0), expected_medians.span(), "wrong median quotes");

        // A later batch at the same timestamp takes the cached medians whatever the extension now returns: DAI's,
        // whose x128 price fills the high limb at 18 decimals, and USDC's and USDT's, which fill the low limb at 6
        let changed: Wad = (9000 * WAD_ONE).into();
        let changed_quotes: Span<Wad> = array![changed, changed, changed].span();
        for duration in durations.span() {
            ekubo_utils::set_wad_prices_for_period(mock_ekubo, eth, quote_tokens, changed_quotes, *duration);
        }
        let median_quotes_per_asset: Span<Span<Wad>> = state
            .ekubo_oracle_adapter
            .get_median_quotes_for_durations(assets, durations.span());
        assert_eq!(*median_quotes_per_asset.at(0), expected_medians.span(), "cached medians not taken");
    }

    // Property: composing only the median quote token's quote matches the median of all three composed quotes, as
    // `get_quotes` returns them, to within 1 wei. At random, the oracle token is worth 0.001 to 10 quote tokens, each
    // quote token prices it within 20% of that, as near-peg stablecoins and a depeg would, and ETH is worth 0.001 to
    // 1,000,000 oracle tokens; the x128 prices are those of an 18-decimal oracle token, like EKUBO
    #[test]
    #[fuzzer(runs: 64, seed: 20261116)]
    fn test_get_median_quotes_for_durations_matches_median_of_quotes(
        base_price: u128, dai_spread: u128, usdc_spread: u128, usdt_spread: u128, eth_price: u128,
    ) {
        let mut state = state();
        let (mock_ekubo, quote_tokens, eth) = pessimistic_setup(ref state);
        let oracle_token: ContractAddress = ekubo_utils::oracle_token(mock_ekubo);

        let base_price: u128 = WAD_ONE / 1000 + base_price % (10 * WAD_ONE);
        let mut spreads: Span<u128> = array![dai_spread, usdc_spread, usdt_spread].span();
        for quote_token in quote_tokens {
            let spread_bps: u128 = 8000 + *spreads.pop_front().unwrap() % 4001;
            let price: Wad = (base_price * spread_bps / 10000).into();
            let quote_decimals: u8 = IERC20Dispatcher { contract_address: *quote_token }.decimals();
            let x128_price: u256 = ekubo_utils::wad_to_x128(price, WAD_DECIMALS, quote_decimals);
            mock_ekubo
                .next_get_price_x128_over_last_for_period(oracle_token, *quote_token, LONG_TWAP_DURATION, x128_price);
        }
        let eth_price: Wad = (WAD_ONE / 1000 + eth_price % (1000000 * WAD_ONE)).into();
        let x128_price: u256 = ekubo_utils::wad_to_x128(eth_price, WAD_DECIMALS, WAD_DECIMALS);
        mock_ekubo.next_get_price_x128_over_last_for_period(eth, oracle_token, LONG_TWAP_DURATION, x128_price);

        let assets: Span<AssetInfo> = array![AssetInfo { address: eth, decimals: WAD_DECIMALS }].span();
        let median_quotes_per_asset: Span<Span<Wad>> = state
            .ekubo_oracle_adapter
            .get_median_quotes_for_durations(assets, array![LONG_TWAP_DURATION].span());
        let median_quote: Wad = *(*median_quotes_per_asset.at(0)).at(0);
        let quotes: Span<Wad> = state.ekubo_oracle_adapter.get_quotes(eth);
        let median_of_quotes: Wad = median_of_three((*quotes.at(0), *quotes.at(1), *quotes.at(2)));

        let error_margin: Wad = 1_u128.into();
        common::assert_equalish(median_quote, median_of_quotes, error_margin, 'median off by more than 1 wei');
    }

    // An oracle token leg parked past every bound is outvoted: the median quote composes with the
    // live leg nearest it, exactly as the median outvotes a zero leg
    #[test]
    fn test_get_median_quotes_for_durations_outvotes_unconvertible_oracle_token_leg() {
        let mut state = state();
        let (mock_ekubo, quote_tokens, eth) = pessimistic_setup(ref state);
        let mut spy = spy_events();

        // ETH is worth exactly one oracle token; the DAI and USDT legs price the oracle token at
        // the real ETH/stable prices, and the USDC leg past every bound. DAI's is the higher of
        // the two live quotes, so it carries the median
        let extreme: u256 = 340282367_u256 * ekubo_utils::TWO_POW_128;
        let legs: Span<u256> = array![ETH_DAI_X128, extreme, ETH_USDT_X128].span();
        for duration in array![SPOT_TWAP_DURATION, LONG_TWAP_DURATION].span() {
            ekubo_utils::set_x128_quotes_for_period(mock_ekubo, eth, quote_tokens, legs, *duration);
        }

        let expected: Wad = converted(ETH_DAI_X128, constants::DAI_DECIMALS);
        assert_eq!(
            fetch_median_quotes(ref state, eth, LONG_TWAP_DURATION), (expected, expected), "dead leg not outvoted",
        );

        // the parked USDC leg is named at each window, with its raw reading
        assert_oracle_token_prices_reported(ref spy, *quote_tokens.at(1), extreme);
    }

    // A leg whose reading floors to a zero Wad is no price: the median outvotes it as it does a zero
    // leg, and it is reported. A pool parked at the bottom of its range reads this way
    #[test]
    fn test_get_median_quotes_for_durations_reports_oracle_token_leg_reading_zero() {
        let mut state = state();
        let (mock_ekubo, quote_tokens, eth) = pessimistic_setup(ref state);
        let mut spy = spy_events();

        // one 2^-128 raw ratio floors to a zero Wad at USDC's 6 decimals; the median of the DAI
        // and USDT quotes and a zero is the lower live quote, USDT's
        let legs: Span<u256> = array![ETH_DAI_X128, 1, ETH_USDT_X128].span();
        for duration in array![SPOT_TWAP_DURATION, LONG_TWAP_DURATION].span() {
            ekubo_utils::set_x128_quotes_for_period(mock_ekubo, eth, quote_tokens, legs, *duration);
        }

        let expected: Wad = converted(ETH_USDT_X128, constants::USDT_DECIMALS);
        assert_eq!(
            fetch_median_quotes(ref state, eth, LONG_TWAP_DURATION), (expected, expected), "zero leg not outvoted",
        );

        assert_oracle_token_prices_reported(ref spy, *quote_tokens.at(1), 1);
    }

    // Two oracle token legs parked past the usable bound are not outvoted: the median is one of them, and an
    // asset cheap enough in the oracle token would compose a quote within the bound from it. The oracle token
    // has no price at such a window, so the asset's quote reads zero, and only the parked legs are reported
    #[test]
    fn test_get_median_quotes_for_durations_two_unconvertible_oracle_token_legs_read_zero() {
        let mut state = state();
        let (mock_ekubo, quote_tokens, eth) = pessimistic_setup(ref state);
        let oracle_token: ContractAddress = ekubo_utils::oracle_token(mock_ekubo);
        let mut spy = spy_events();

        // twice the usable bound at USDC's and USDT's 6 decimals, with ETH worth a thousandth of an oracle
        // token, so that its quote through either parked leg lies within the bound
        let past_bound: u256 = 2 * ekubo_utils::TWO_POW_128;
        let legs: Span<u256> = array![ETH_DAI_X128, past_bound, past_bound].span();
        let eth_price_in_oracle_token: u256 = ekubo_utils::TWO_POW_128 / 1000;
        for duration in array![SPOT_TWAP_DURATION, LONG_TWAP_DURATION].span() {
            ekubo_utils::set_x128_quotes_for_period(mock_ekubo, eth, quote_tokens, legs, *duration);
            mock_ekubo
                .next_get_price_x128_over_last_for_period(eth, oracle_token, *duration, eth_price_in_oracle_token);
        }
        let quote_through_parked_leg: Option<Wad> = checked_convert_ekubo_oracle_price_to_wad(
            past_bound / 1000, WAD_DECIMALS, constants::USDC_DECIMALS,
        );
        assert(quote_through_parked_leg.unwrap().is_non_zero(), 'quote not within the bound');

        assert_eq!(
            fetch_median_quotes(ref state, eth, LONG_TWAP_DURATION),
            (Zero::zero(), Zero::zero()),
            "priced from a parked leg",
        );

        assert_only_oracle_token_prices_reported(ref spy, 4);
    }

    // A zero leg and a leg past the bound leave one price, which no other leg confirms: the oracle token has no
    // price at such a window either
    #[test]
    fn test_get_median_quotes_for_durations_single_usable_oracle_token_leg_reads_zero() {
        let mut state = state();
        let (mock_ekubo, quote_tokens, eth) = pessimistic_setup(ref state);
        let mut spy = spy_events();

        let past_bound: u256 = 2 * ekubo_utils::TWO_POW_128;
        let legs: Span<u256> = array![ETH_DAI_X128, 1, past_bound].span();
        for duration in array![SPOT_TWAP_DURATION, LONG_TWAP_DURATION].span() {
            ekubo_utils::set_x128_quotes_for_period(mock_ekubo, eth, quote_tokens, legs, *duration);
        }

        assert_eq!(
            fetch_median_quotes(ref state, eth, LONG_TWAP_DURATION),
            (Zero::zero(), Zero::zero()),
            "priced from a single leg",
        );

        assert_only_oracle_token_prices_reported(ref spy, 4);
    }

    // `count` reports, each of an oracle token leg: the asset's own pool is not named for a quote that is missing
    // because the oracle token has no price
    fn assert_only_oracle_token_prices_reported(ref spy: EventSpy, count: u32) {
        let events = spy.get_events().events;
        assert_eq!(events.len(), count, "wrong number of events");
        for (_, event) in events {
            assert_eq!(event.keys[1], @selector!("UnusableOracleTokenPrice"), "wrong event");
        }
    }

    // `quote_token`'s leg of the oracle token is the only one reported, once per window, with its
    // raw reading
    fn assert_oracle_token_prices_reported(ref spy: EventSpy, quote_token: ContractAddress, price_x128: u256) {
        let events = spy.get_events().events;
        assert_eq!(events.len(), 2, "wrong number of events");
        let mut durations: Span<u64> = array![SPOT_TWAP_DURATION, LONG_TWAP_DURATION].span();
        for (_, event) in events {
            assert_eq!(event.keys[1], @selector!("UnusableOracleTokenPrice"), "wrong event");
            assert_eq!(*event.data.at(0), quote_token.into(), "wrong quote token");
            assert_eq!(*event.data.at(1), (*durations.pop_front().unwrap()).into(), "wrong duration");
            assert_eq!(*event.data.at(2), price_x128.low.into(), "wrong raw low");
            assert_eq!(*event.data.at(3), price_x128.high.into(), "wrong raw high");
        }
    }

    // An asset leg parked past every bound composes no quote: that window's median quote reads
    // zero, as an empty pair reads, and the leg is reported under its caller
    #[test]
    fn test_get_median_quotes_for_durations_extreme_asset_leg_reads_zero() {
        let mut state = state();
        let (mock_ekubo, quote_tokens, eth) = pessimistic_setup(ref state);
        let oracle_token: ContractAddress = ekubo_utils::oracle_token(mock_ekubo);
        let caller: ContractAddress = 'class adapter'.try_into().unwrap();
        let mut spy = spy_events();

        set_oracle_token_prices(mock_ekubo, eth, quote_tokens, 1, SPOT_TWAP_DURATION);
        set_oracle_token_prices(mock_ekubo, eth, quote_tokens, 1, LONG_TWAP_DURATION);
        let extreme: u256 = 340282367_u256 * ekubo_utils::TWO_POW_128;
        mock_ekubo.next_get_price_x128_over_last_for_period(eth, oracle_token, LONG_TWAP_DURATION, extreme);

        start_cheat_caller_address(test_address(), caller);
        let (spot_quote, twap_quote) = fetch_median_quotes(ref state, eth, LONG_TWAP_DURATION);
        stop_cheat_caller_address(test_address());
        assert_eq!(spot_quote, expected_median_quote(1), "wrong spot quote");
        assert_eq!(twap_quote, Zero::zero(), "extreme asset leg not zero");

        // the parked asset pool is named for its missing TWAP quote, with its raw reading
        let events = spy.get_events().events;
        assert_eq!(events.len(), 1, "wrong number of events");
        let (_, event) = events.at(0);
        assert_eq!(event.keys[1], @selector!("UnusableQuoteLeg"), "wrong event");
        assert_eq!(*event.data.at(0), caller.into(), "wrong caller");
        assert_eq!(*event.data.at(1), eth.into(), "wrong base");
        assert_eq!(*event.data.at(2), oracle_token.into(), "wrong quote token");
        assert_eq!(*event.data.at(3), LONG_TWAP_DURATION.into(), "wrong duration");
        assert_eq!(*event.data.at(4), extreme.low.into(), "wrong raw low");
        assert_eq!(*event.data.at(5), extreme.high.into(), "wrong raw high");
    }

    // A leg whose read reverts — the extension's answer for a pool held at an extreme tick for the
    // whole window — answers as an empty pair does: zero, outvoted by the live legs, and the batch
    // carries on instead of the revert aborting the update for every yang
    #[test]
    fn test_get_median_quotes_for_durations_reverting_oracle_token_leg_is_outvoted() {
        let mut state = state();
        let (mock_ekubo, quote_tokens, eth) = pessimistic_setup(ref state);
        let oracle_token: ContractAddress = ekubo_utils::oracle_token(mock_ekubo);
        let mut spy = spy_events();

        // the real ETH/stable prices on every leg, with the USDC leg reverting at both windows
        set_spot_and_twap_oracle_token_prices(mock_ekubo, eth, quote_tokens, 1, 1);
        for duration in array![SPOT_TWAP_DURATION, LONG_TWAP_DURATION].span() {
            mock_ekubo.next_get_price_x128_over_last_reverts(oracle_token, *quote_tokens.at(1), *duration);
        }

        // DAI's and USDT's are the live legs, and the lower of their quotes, USDT's, carries the median
        let expected: Wad = converted(ETH_USDT_X128, constants::USDT_DECIMALS);
        assert_eq!(
            fetch_median_quotes(ref state, eth, LONG_TWAP_DURATION), (expected, expected), "reverting leg not outvoted",
        );

        // the reverting leg reports as a pair without data does, with a zero raw reading
        assert_oracle_token_prices_reported(ref spy, *quote_tokens.at(1), Zero::zero());
    }

    // An asset whose own read reverts composes no quote: that window's median quote reads zero, as
    // an empty pair reads, and the batch carries on instead of the revert aborting the update for
    // every yang
    #[test]
    fn test_get_median_quotes_for_durations_reverting_asset_leg_reads_zero() {
        let mut state = state();
        let (mock_ekubo, quote_tokens, eth) = pessimistic_setup(ref state);
        let oracle_token: ContractAddress = ekubo_utils::oracle_token(mock_ekubo);
        let caller: ContractAddress = 'class adapter'.try_into().unwrap();
        let mut spy = spy_events();

        set_oracle_token_prices(mock_ekubo, eth, quote_tokens, 1, SPOT_TWAP_DURATION);
        set_oracle_token_prices(mock_ekubo, eth, quote_tokens, 1, LONG_TWAP_DURATION);
        mock_ekubo.next_get_price_x128_over_last_reverts(eth, oracle_token, LONG_TWAP_DURATION);

        start_cheat_caller_address(test_address(), caller);
        let (spot_quote, twap_quote) = fetch_median_quotes(ref state, eth, LONG_TWAP_DURATION);
        stop_cheat_caller_address(test_address());
        assert_eq!(spot_quote, expected_median_quote(1), "wrong spot quote");
        assert_eq!(twap_quote, Zero::zero(), "reverting asset leg not zero");

        // the reverting asset pool reports as a pair without data does, with a zero raw reading
        let events = spy.get_events().events;
        assert_eq!(events.len(), 1, "wrong number of events");
        let (_, event) = events.at(0);
        assert_eq!(event.keys[1], @selector!("UnusableQuoteLeg"), "wrong event");
        assert_eq!(*event.data.at(0), caller.into(), "wrong caller");
        assert_eq!(*event.data.at(1), eth.into(), "wrong base");
        assert_eq!(*event.data.at(2), oracle_token.into(), "wrong quote token");
        assert_eq!(*event.data.at(3), LONG_TWAP_DURATION.into(), "wrong duration");
        assert_eq!(*event.data.at(4), 0, "wrong raw low");
        assert_eq!(*event.data.at(5), 0, "wrong raw high");
    }
}
