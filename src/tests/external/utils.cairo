pub mod pragma_utils {
    use core::num::traits::Pow;
    use opus::constants::{ETH_USD_PAIR_ID, PRAGMA_DECIMALS, WBTC_USD_PAIR_ID};
    use opus::interfaces::IERC20::IERC20DispatcherTrait;
    use opus::mock::mock_pragma::{IMockPragmaDispatcher, IMockPragmaDispatcherTrait};
    use opus::tests::common;
    use opus::types::pragma::PragmaPricesResponse;
    use snforge_std::{ContractClass, ContractClassTrait, DeclareResultTrait, declare};
    use starknet::ContractAddress;
    use wadray::{WAD_ONE, Wad};

    //
    // Constants
    //

    pub const FRESHNESS_THRESHOLD: u64 = 30 * 60; // 30 minutes * 60 seconds
    pub const SOURCES_THRESHOLD: u32 = 3;
    pub const UPDATE_FREQUENCY: u64 = 10 * 60; // 10 minutes * 60 seconds
    pub const DEFAULT_NUM_SOURCES: u32 = 5;
    pub const PEPE_USD_PAIR_ID: felt252 = 'PEPE/USD';

    pub const PRAGMA_SCALE: u128 = 10_u128.pow(PRAGMA_DECIMALS.into());

    //
    // Test setup helpers
    //

    pub fn mock_pragma_deploy(mock_pragma_class: Option<ContractClass>) -> IMockPragmaDispatcher {
        let mut calldata: Array<felt252> = ArrayTrait::new();
        let mock_pragma_class = mock_pragma_class.unwrap_or(*declare("mock_pragma").unwrap().contract_class());
        let (mock_pragma_addr, _) = mock_pragma_class.deploy(@calldata).expect('mock pragma deploy failed');
        IMockPragmaDispatcher { contract_address: mock_pragma_addr }
    }

    //
    // Helpers
    //

    pub fn convert_price_to_pragma_scale(price: Wad) -> u128 {
        price.into() / (WAD_ONE / PRAGMA_SCALE)
    }

    pub fn get_pair_id_for_yang(yang: ContractAddress) -> felt252 {
        let erc20 = common::erc20(yang);
        let symbol: felt252 = erc20.symbol();

        if symbol == 'ETH' {
            ETH_USD_PAIR_ID
        } else if symbol == 'WBTC' {
            WBTC_USD_PAIR_ID
        } else if symbol == 'PEPE' {
            PEPE_USD_PAIR_ID
        } else {
            0
        }
    }

    // Helper function to add a valid price update to the mock Pragma oracle
    // using default values for decimals and number of sources.
    pub fn mock_valid_price_update(
        mock_pragma: IMockPragmaDispatcher, yang: ContractAddress, price: Wad, timestamp: u64,
    ) {
        let price = convert_price_to_pragma_scale(price);
        let response = PragmaPricesResponse {
            price,
            decimals: PRAGMA_DECIMALS.into(),
            last_updated_timestamp: timestamp,
            num_sources_aggregated: DEFAULT_NUM_SOURCES,
            expiration_timestamp: Option::None,
        };
        let pair_id: felt252 = get_pair_id_for_yang(yang);
        mock_pragma.next_get_data(pair_id, response);
        mock_pragma.next_calculate_twap(pair_id, (price, PRAGMA_DECIMALS.into()));
    }
}

pub mod ekubo_utils {
    use core::num::traits::Pow;
    use opus::external::ekubo::ekubo::SPOT_TWAP_DURATION;
    use opus::external::interfaces::{IEkuboOracleExtensionDispatcher, IEkuboOracleExtensionDispatcherTrait};
    use opus::interfaces::IERC20::{IERC20Dispatcher, IERC20DispatcherTrait};
    use opus::mock::mock_ekubo_core::{IMockEkuboCoreDispatcher, IMockEkuboCoreDispatcherTrait};
    use opus::mock::mock_ekubo_oracle_extension::{
        IMockEkuboOracleExtensionDispatcher, IMockEkuboOracleExtensionDispatcherTrait,
    };
    use opus::tests::common;
    use opus::utils::ekubo_oracle_adapter::ekubo_oracle_adapter_component::oracle_pool_key;
    use snforge_std::{
        ContractClass, ContractClassTrait, DeclareResultTrait, declare, start_cheat_block_timestamp_global,
    };
    use starknet::ContractAddress;
    use wadray::{WAD_ONE, WAD_SCALE, Wad};

    #[derive(Copy, Drop)]
    pub struct EkuboTestConfig {
        pub ekubo: ContractAddress,
        pub mock_ekubo: IMockEkuboOracleExtensionDispatcher,
        pub quote_tokens: Span<ContractAddress>,
    }

    //
    // Constants
    //

    pub const EKUBO_TWAP_DURATION: u64 = 6 * 60 * 60; // 6 hours
    pub const DEPLOYMENT_TS: u64 = 1700000000;
    pub const TWO_POW_128: u256 = 0x100000000000000000000000000000000;
    // The mock extension's oracle token has no more decimals than any quote token, so its price of
    // exactly one quote token is an exact x128 integer, and the quotes composed through it convert
    // exactly
    pub const ORACLE_TOKEN_DECIMALS: u8 = 6;
    // Any non-zero liquidity: the Ekubo oracle only checks that a quote token's oracle pool is not empty
    pub const ORACLE_POOL_LIQUIDITY: u128 = WAD_ONE;

    //
    // Test setup helpers
    //

    // Deploys at `DEPLOYMENT_TS`: the oracle matches cached prices by block timestamp, and the empty cache entry
    // reads as cached at timestamp zero
    pub fn ekubo_deploy(
        mock_ekubo_oracle_extension_class: Option<ContractClass>, token_class: Option<ContractClass>,
    ) -> EkuboTestConfig {
        start_cheat_block_timestamp_global(DEPLOYMENT_TS);

        let quote_tokens: Span<ContractAddress> = common::quote_tokens(token_class);
        let mock_ekubo: IMockEkuboOracleExtensionDispatcher = mock_extension_deploy(
            mock_ekubo_oracle_extension_class, token_class, quote_tokens,
        );
        let mock_core: IMockEkuboCoreDispatcher = mock_core_deploy(mock_ekubo, quote_tokens);
        let mut calldata: Array<felt252> = array![
            common::EKUBO_ADMIN.into(),
            mock_ekubo.contract_address.into(),
            mock_core.contract_address.into(),
            EKUBO_TWAP_DURATION.into(),
        ];
        quote_tokens.serialize(ref calldata);

        let ekubo_class = *declare("ekubo").unwrap().contract_class();
        let (ekubo, _) = ekubo_class.deploy(@calldata).expect('ekubo deploy failed');

        EkuboTestConfig { ekubo, mock_ekubo, quote_tokens }
    }

    // Deploys the mock extension around a fresh oracle token, worth exactly one of each of
    // `quote_tokens` at every duration
    pub fn mock_extension_deploy(
        mock_ekubo_oracle_extension_class: Option<ContractClass>,
        token_class: Option<ContractClass>,
        quote_tokens: Span<ContractAddress>,
    ) -> IMockEkuboOracleExtensionDispatcher {
        let oracle_token: ContractAddress = common::deploy_token(
            'Ekubo Token', 'EKUBO', ORACLE_TOKEN_DECIMALS.into(), WAD_ONE.into(), common::ADMIN, token_class,
        );
        let mock_ekubo = common::mock_ekubo_oracle_extension_deploy(mock_ekubo_oracle_extension_class, oracle_token);
        for quote_token in quote_tokens {
            let quote_decimals: u8 = IERC20Dispatcher { contract_address: *quote_token }.decimals();
            let unit_price: u256 = TWO_POW_128 * 10_u256.pow((quote_decimals - ORACLE_TOKEN_DECIMALS).into());
            mock_ekubo.next_get_price_x128_over_last(oracle_token, *quote_token, unit_price);
        }
        mock_ekubo
    }

    // Deploys a mock Ekubo Core in which the oracle pool of each of `quote_tokens` against `mock_ekubo`'s oracle token
    // holds liquidity, as configuring them as quote tokens requires
    pub fn mock_core_deploy(
        mock_ekubo: IMockEkuboOracleExtensionDispatcher, quote_tokens: Span<ContractAddress>,
    ) -> IMockEkuboCoreDispatcher {
        let mock_core_class = *declare("mock_ekubo_core").unwrap().contract_class();
        let (mock_core_addr, _) = mock_core_class.deploy(@array![]).expect('mock core deploy failed');
        let mock_core = IMockEkuboCoreDispatcher { contract_address: mock_core_addr };

        let oracle_token: ContractAddress = oracle_token(mock_ekubo);
        for quote_token in quote_tokens {
            let pool_key = oracle_pool_key(mock_ekubo.contract_address, oracle_token, *quote_token);
            mock_core.set_pool_liquidity(pool_key, ORACLE_POOL_LIQUIDITY);
        }

        mock_core
    }

    //
    // Helpers
    //

    // Exact inverse of `checked_convert_ekubo_oracle_price_to_wad`, below its usable bound: the
    // returned x128 value converts back to exactly `price` (ceiling division; the scale is always
    // below 2^128, so the rounding error vanishes under the final floor division).
    pub fn wad_to_x128(price: Wad, base_decimals: u8, quote_decimals: u8) -> u256 {
        let wad_scale: u256 = WAD_SCALE.into();
        let scale: u256 = if quote_decimals <= base_decimals {
            wad_scale * 10_u256.pow((base_decimals - quote_decimals).into())
        } else {
            wad_scale / 10_u256.pow((quote_decimals - base_decimals).into())
        };
        let price_val: u128 = price.into();
        let n: u256 = price_val.into() * TWO_POW_128;
        (n + scale - 1) / scale
    }

    pub fn oracle_token(mock_ekubo: IMockEkuboOracleExtensionDispatcher) -> ContractAddress {
        IEkuboOracleExtensionDispatcher { contract_address: mock_ekubo.contract_address }.get_oracle_token()
    }

    // Sets the mock extension's price of `asset` in `quote_token` over `period` such that the
    // converted price is exactly `price`; quotes against the quote tokens are composed through the
    // oracle token instead, so this prices the pairs read directly (e.g. the agreement leg)
    pub fn set_pair_wad_price_for_period(
        mock_ekubo: IMockEkuboOracleExtensionDispatcher,
        asset: ContractAddress,
        quote_token: ContractAddress,
        period: u64,
        price: Wad,
    ) {
        let base_decimals: u8 = IERC20Dispatcher { contract_address: asset }.decimals();
        let quote_decimals: u8 = IERC20Dispatcher { contract_address: quote_token }.decimals();
        mock_ekubo
            .next_get_price_x128_over_last_for_period(
                asset, quote_token, period, wad_to_x128(price, base_decimals, quote_decimals),
            );
    }

    // Sets `asset`'s quotes in `quote_tokens` over `period` to exactly `prices` (x128): the asset is
    // worth exactly one oracle token, and the oracle token's price in each quote token carries that
    // quote, which moves every other asset's quotes over `period` with it
    pub fn set_x128_quotes_for_period(
        mock_ekubo: IMockEkuboOracleExtensionDispatcher,
        asset: ContractAddress,
        quote_tokens: Span<ContractAddress>,
        mut prices: Span<u256>,
        period: u64,
    ) {
        assert_eq!(quote_tokens.len(), prices.len(), "unequal len");

        let oracle_token: ContractAddress = oracle_token(mock_ekubo);
        if asset != oracle_token {
            mock_ekubo.next_get_price_x128_over_last_for_period(asset, oracle_token, period, TWO_POW_128);
        }
        for quote_token in quote_tokens {
            mock_ekubo
                .next_get_price_x128_over_last_for_period(
                    oracle_token, *quote_token, period, *prices.pop_front().unwrap(),
                );
        }
    }

    // As `set_x128_quotes_for_period`, at every duration
    pub fn set_x128_quotes(
        mock_ekubo: IMockEkuboOracleExtensionDispatcher,
        asset: ContractAddress,
        quote_tokens: Span<ContractAddress>,
        mut prices: Span<u256>,
    ) {
        assert_eq!(quote_tokens.len(), prices.len(), "unequal len");

        let oracle_token: ContractAddress = oracle_token(mock_ekubo);
        if asset != oracle_token {
            mock_ekubo.next_get_price_x128_over_last(asset, oracle_token, TWO_POW_128);
        }
        for quote_token in quote_tokens {
            mock_ekubo.next_get_price_x128_over_last(oracle_token, *quote_token, *prices.pop_front().unwrap());
        }
    }

    // Sets `asset`'s quotes in `quote_tokens` over `period` to exactly `prices` (wad), as
    // `set_x128_quotes_for_period` does
    pub fn set_wad_prices_for_period(
        mock_ekubo: IMockEkuboOracleExtensionDispatcher,
        asset: ContractAddress,
        quote_tokens: Span<ContractAddress>,
        mut prices: Span<Wad>,
        period: u64,
    ) {
        assert_eq!(quote_tokens.len(), prices.len(), "unequal len");

        let base_decimals: u8 = IERC20Dispatcher { contract_address: asset }.decimals();
        let mut x128_prices: Array<u256> = Default::default();
        for quote_token in quote_tokens {
            let quote_decimals: u8 = IERC20Dispatcher { contract_address: *quote_token }.decimals();
            x128_prices.append(wad_to_x128(*prices.pop_front().unwrap(), base_decimals, quote_decimals));
        }
        set_x128_quotes_for_period(mock_ekubo, asset, quote_tokens, x128_prices.span(), period);
    }

    // Prices `asset` at exactly `price` in every quote token at both the spot (60s) and the long
    // (6h) durations, as `set_uniform_wad_price_for_period` does
    pub fn set_uniform_wad_price(
        mock_ekubo: IMockEkuboOracleExtensionDispatcher,
        asset: ContractAddress,
        quote_tokens: Span<ContractAddress>,
        price: Wad,
    ) {
        set_uniform_wad_price_for_period(mock_ekubo, asset, quote_tokens, price, SPOT_TWAP_DURATION);
        set_uniform_wad_price_for_period(mock_ekubo, asset, quote_tokens, price, EKUBO_TWAP_DURATION);
    }

    // Prices `asset` at exactly `price` in every quote token over `period`, through its price in the
    // oracle token, which is worth exactly one of each quote token as deployed. The oracle token
    // itself is priced through its price in each quote token, which moves every other asset's quotes
    // with it
    pub fn set_uniform_wad_price_for_period(
        mock_ekubo: IMockEkuboOracleExtensionDispatcher,
        asset: ContractAddress,
        quote_tokens: Span<ContractAddress>,
        price: Wad,
        period: u64,
    ) {
        let oracle_token: ContractAddress = oracle_token(mock_ekubo);
        if asset == oracle_token {
            set_wad_prices_for_period(mock_ekubo, asset, quote_tokens, array![price, price, price].span(), period);
            return;
        }

        let base_decimals: u8 = IERC20Dispatcher { contract_address: asset }.decimals();
        let asset_price: u256 = wad_to_x128(price, base_decimals, ORACLE_TOKEN_DECIMALS);
        mock_ekubo.next_get_price_x128_over_last_for_period(asset, oracle_token, period, asset_price);
    }

    // Prices `asset` at exactly `price` against each of `quote_tokens` as a pair read directly at
    // every duration, as the extension reports it to a pair query (e.g. an agreement leg against a
    // quote token); quotes are composed through the oracle token instead
    pub fn set_pair_wad_prices(
        mock_ekubo: IMockEkuboOracleExtensionDispatcher,
        asset: ContractAddress,
        quote_tokens: Span<ContractAddress>,
        price: Wad,
    ) {
        let base_decimals: u8 = IERC20Dispatcher { contract_address: asset }.decimals();
        for quote_token in quote_tokens {
            let quote_decimals: u8 = IERC20Dispatcher { contract_address: *quote_token }.decimals();
            mock_ekubo
                .next_get_price_x128_over_last(asset, *quote_token, wad_to_x128(price, base_decimals, quote_decimals));
        }
    }
}

pub mod independent_utils {
    use opus::constants::{ETH_USD_PAIR_ID, PRAGMA_DECIMALS};
    use opus::external::independent_adapter::{IIndependentAdapterDispatcher, IIndependentAdapterDispatcherTrait};
    use opus::external::roles::independent_adapter_roles;
    use opus::mock::mock_ekubo_oracle_extension::IMockEkuboOracleExtensionDispatcher;
    use opus::mock::mock_pragma::{IMockPragmaDispatcher, IMockPragmaDispatcherTrait};
    use opus::tests::common;
    use opus::tests::external::utils::{ekubo_utils, pragma_utils};
    use opus::types::pragma::{AggregationMode, PairSettings, PragmaPricesResponse};
    use snforge_std::{
        CheatSpan, ContractClassTrait, DeclareResultTrait, cheat_caller_address, declare,
        start_cheat_block_timestamp_global,
    };
    use starknet::{ContractAddress, get_block_timestamp, get_contract_address};
    use wadray::{RAY_PERCENT, WAD_ONE, Wad};

    #[derive(Copy, Drop)]
    pub struct IndependentTestConfig {
        pub independent: ContractAddress,
        pub mock_pragma: IMockPragmaDispatcher,
        pub mock_ekubo: IMockEkuboOracleExtensionDispatcher,
        pub ekubo: ContractAddress,
        pub quote_tokens: Span<ContractAddress>,
        pub eth: ContractAddress,
    }

    //
    // Constants
    //

    pub const IND_ADMIN: ContractAddress = 'independent admin'.try_into().unwrap();
    pub const FRESHNESS: u64 = 30 * 60; // 30 minutes
    pub const EPSILON: u128 = 3 * RAY_PERCENT; // ray
    pub const ETH_INIT_PRICE: u128 = 2000 * WAD_ONE;

    //
    // Test setup helpers
    //

    pub fn independent_deploy() -> IndependentTestConfig {
        start_cheat_block_timestamp_global(ekubo_utils::DEPLOYMENT_TS);

        let token_class = common::declare_token();
        let ekubo_cfg = ekubo_utils::ekubo_deploy(Option::None, Option::Some(token_class));
        let mock_pragma: IMockPragmaDispatcher = pragma_utils::mock_pragma_deploy(Option::None);
        let eth: ContractAddress = common::eth_token_deploy(Option::Some(token_class));

        let mut calldata: Array<felt252> = array![
            IND_ADMIN.into(),
            mock_pragma.contract_address.into(),
            mock_pragma.contract_address.into(),
            ekubo_cfg.ekubo.into(),
            FRESHNESS.into(),
            pragma_utils::SOURCES_THRESHOLD.into(),
            EPSILON.into(),
        ];
        let independent_class = *declare("independent_adapter").unwrap().contract_class();
        let (independent, _) = independent_class.deploy(@calldata).expect('independent deploy failed');

        // fetch is role-gated: the tests drive it directly as the Seer would
        common::grant_role_for_address(independent, independent_adapter_roles::FETCH, get_contract_address());

        // provide valid probe responses for the sanity checks in `set_pair_settings`
        pragma_utils::mock_valid_price_update(mock_pragma, eth, ETH_INIT_PRICE.into(), get_block_timestamp());
        ekubo_utils::set_uniform_wad_price(ekubo_cfg.mock_ekubo, eth, ekubo_cfg.quote_tokens, ETH_INIT_PRICE.into());

        cheat_caller_address(independent, IND_ADMIN, CheatSpan::TargetCalls(1));
        IIndependentAdapterDispatcher { contract_address: independent }.set_pair_settings(eth, eth_pair_settings());

        IndependentTestConfig {
            independent,
            mock_pragma,
            mock_ekubo: ekubo_cfg.mock_ekubo,
            ekubo: ekubo_cfg.ekubo,
            quote_tokens: ekubo_cfg.quote_tokens,
            eth,
        }
    }

    //
    // Helpers
    //

    pub fn eth_pair_settings() -> PairSettings {
        PairSettings { pair_id: ETH_USD_PAIR_ID, aggregation_mode: AggregationMode::Median }
    }

    // Sets a spot reading that is invalid solely due to too few aggregated sources
    pub fn mock_invalid_sources_update(mock_pragma: IMockPragmaDispatcher, spot: Wad, timestamp: u64) {
        let response = PragmaPricesResponse {
            price: pragma_utils::convert_price_to_pragma_scale(spot),
            decimals: PRAGMA_DECIMALS.into(),
            last_updated_timestamp: timestamp,
            num_sources_aggregated: pragma_utils::SOURCES_THRESHOLD - 1,
            expiration_timestamp: Option::None,
        };
        mock_pragma.next_get_data(ETH_USD_PAIR_ID, response);
    }
}

pub mod native_utils {
    use opus::external::ekubo::ekubo::SPOT_TWAP_DURATION;
    use opus::external::native_adapter::native_adapter::OBS_PERIOD;
    use opus::external::native_adapter::{INativeAdapterDispatcher, INativeAdapterDispatcherTrait};
    use opus::external::roles::native_adapter_roles;
    use opus::interfaces::IClassAdapter::IClassAdapterDispatcher;
    use opus::mock::mock_ekubo_core::{IMockEkuboCoreDispatcher, IMockEkuboCoreDispatcherTrait};
    use opus::mock::mock_ekubo_oracle_extension::IMockEkuboOracleExtensionDispatcher;
    use opus::tests::common;
    use opus::tests::external::utils::ekubo_utils;
    use opus::types::BoundDirective;
    use opus::types::ekubo::PoolKey;
    use snforge_std::{
        CheatSpan, ContractClassTrait, DeclareResultTrait, cheat_caller_address, declare,
        start_cheat_block_timestamp_global,
    };
    use starknet::{ContractAddress, get_block_timestamp, get_contract_address};
    use wadray::{WAD_ONE, Wad};

    #[derive(Copy, Drop)]
    pub struct NativeTestConfig {
        pub native: ContractAddress,
        pub mock_core: IMockEkuboCoreDispatcher,
        pub mock_ekubo: IMockEkuboOracleExtensionDispatcher,
        pub ekubo: ContractAddress,
        pub quote_tokens: Span<ContractAddress>,
        pub oracle_token: ContractAddress,
        pub eth: ContractAddress,
        pub ref_quote: ContractAddress,
    }

    //
    // Constants
    //

    pub const NAT_ADMIN: ContractAddress = 'native admin'.try_into().unwrap();
    // A non-oracle extension for reference pools; any non-zero address distinct from the
    // mock oracle extension satisfies the distinctness invariant
    pub const REF_EXTENSION: ContractAddress = 'ref extension'.try_into().unwrap();
    pub const TICK_SPACING: u128 = 354892;
    pub const REF_POOL_LIQUIDITY: u128 = 1000000;
    // Pessimistic median price of ETH vs the stable quote tokens
    pub const ETH_PRICE: u128 = 2000 * WAD_ONE;
    // Price of ETH vs the reference pool counterpart token (sqrt_ratio = 2^128 at equal decimals)
    pub const REF_PRICE: u128 = WAD_ONE;
    // Pessimistic median price of the oracle token vs the stable quote tokens: exactly one of
    // each, as the mock extension is deployed
    pub const ORACLE_TOKEN_PRICE: u128 = WAD_ONE;

    //
    // Test setup helpers
    //

    pub fn native_deploy() -> NativeTestConfig {
        start_cheat_block_timestamp_global(ekubo_utils::DEPLOYMENT_TS);

        let token_class = common::declare_token();
        let ekubo_cfg = ekubo_utils::ekubo_deploy(Option::None, Option::Some(token_class));

        let mock_core_class = *declare("mock_ekubo_core").unwrap().contract_class();
        let (mock_core_addr, _) = mock_core_class.deploy(@array![]).expect('mock core deploy failed');
        let mock_core = IMockEkuboCoreDispatcher { contract_address: mock_core_addr };

        let oracle_token: ContractAddress = ekubo_utils::oracle_token(ekubo_cfg.mock_ekubo);
        let eth: ContractAddress = common::eth_token_deploy(Option::Some(token_class));
        let ref_quote: ContractAddress = common::deploy_token(
            'Reference Quote', 'REFQ', 18, WAD_ONE.into(), common::ADMIN, Option::Some(token_class),
        );

        let calldata: Array<felt252> = array![
            NAT_ADMIN.into(), mock_core_addr.into(), ekubo_cfg.ekubo.into(), oracle_token.into(),
        ];
        let native_class = *declare("native_adapter").unwrap().contract_class();
        let (native, _) = native_class.deploy(@calldata).expect('native deploy failed');

        // fetch is role-gated: the tests drive it directly as the Seer would
        common::grant_role_for_address(native, native_adapter_roles::FETCH, get_contract_address());

        NativeTestConfig {
            native,
            mock_core,
            mock_ekubo: ekubo_cfg.mock_ekubo,
            ekubo: ekubo_cfg.ekubo,
            quote_tokens: ekubo_cfg.quote_tokens,
            oracle_token,
            eth,
            ref_quote,
        }
    }

    //
    // Helpers
    //

    pub fn eth_ref_pool(cfg: NativeTestConfig) -> PoolKey {
        PoolKey { token0: cfg.eth, token1: cfg.ref_quote, fee: 0, tick_spacing: TICK_SPACING, extension: REF_EXTENSION }
    }

    pub fn set_reference_pool(cfg: NativeTestConfig, asset: ContractAddress, pool: PoolKey, minimum_liquidity: u128) {
        cheat_caller_address(cfg.native, NAT_ADMIN, CheatSpan::TargetCalls(1));
        INativeAdapterDispatcher { contract_address: cfg.native }.set_reference_pool(asset, pool, minimum_liquidity);
    }

    // Configures ETH end-to-end: reference pool (live, spot exactly 1 wad via sqrt_ratio =
    // 2^128 at equal decimals), pessimistic pricing legs vs the stables, and an agreeing
    // extension spot leg vs the reference counterpart token, priced before the pin probes them
    pub fn setup_eth(cfg: NativeTestConfig) -> PoolKey {
        let pool: PoolKey = eth_ref_pool(cfg);
        cfg.mock_core.set_pool_liquidity(pool, REF_POOL_LIQUIDITY);
        cfg.mock_core.set_pool_price(pool, ekubo_utils::TWO_POW_128);
        ekubo_utils::set_uniform_wad_price(cfg.mock_ekubo, cfg.eth, cfg.quote_tokens, ETH_PRICE.into());
        ekubo_utils::set_pair_wad_price_for_period(
            cfg.mock_ekubo, cfg.eth, cfg.ref_quote, SPOT_TWAP_DURATION, REF_PRICE.into(),
        );
        set_reference_pool(cfg, cfg.eth, pool, REF_POOL_LIQUIDITY);
        pool
    }

    // Performs `count` fetches spaced OBS_PERIOD apart (one periodic liveness observation each),
    // returning the result of the last fetch
    pub fn periodic_fetches(
        cfg: NativeTestConfig, asset: ContractAddress, count: u32,
    ) -> Result<(Wad, BoundDirective), felt252> {
        let adapter = IClassAdapterDispatcher { contract_address: cfg.native };
        let mut result = common::fetch_one(adapter, asset);
        let mut i: u32 = 1;
        while i < count {
            start_cheat_block_timestamp_global(get_block_timestamp() + OBS_PERIOD);
            result = common::fetch_one(adapter, asset);
            i += 1;
        }
        result
    }
}
