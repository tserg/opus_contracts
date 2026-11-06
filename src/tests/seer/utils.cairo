pub mod seer_utils {
    use core::num::traits::{Pow, Sqrt};
    use opus::core::roles::shrine_roles;
    use opus::external::independent_oracle::{IIndependentOracleDispatcher, IIndependentOracleDispatcherTrait};
    use opus::external::native_oracle::native_oracle::REQUIRED_LIVE_OBS;
    use opus::external::native_oracle::{INativeOracleDispatcher, INativeOracleDispatcherTrait};
    use opus::interfaces::IClassOracle::{IClassOracleDispatcher, IClassOracleDispatcherTrait};
    use opus::interfaces::IERC20::IERC20DispatcherTrait;
    use opus::interfaces::ISeer::{ISeerDispatcher, ISeerDispatcherTrait};
    use opus::interfaces::ISentinel::ISentinelDispatcher;
    use opus::interfaces::IShrine::IShrineDispatcher;
    use opus::mock::mock_ekubo_core::{IMockEkuboCoreDispatcher, IMockEkuboCoreDispatcherTrait};
    use opus::mock::mock_ekubo_oracle_extension::{IMockEkuboOracleExtensionDispatcher, set_next_ekubo_prices};
    use opus::mock::mock_pragma::IMockPragmaDispatcher;
    use opus::tests::common;
    use opus::tests::external::utils::pragma_utils;
    use opus::tests::sentinel::utils::sentinel_utils;
    use opus::types::ekubo::PoolKey;
    use opus::types::pragma::{AggregationMode, PairSettings};
    use opus::types::{GuardParams, ReferencePool, YangOracleClass};
    use opus::utils::ekubo_oracle_adapter::{IEkuboOracleAdapterDispatcher, IEkuboOracleAdapterDispatcherTrait};
    use opus::utils::price_guard::IPriceGuardDispatcher;
    use snforge_std::{CheatSpan, ContractClass, ContractClassTrait, DeclareResultTrait, cheat_caller_address, declare};
    use starknet::{ContractAddress, get_block_timestamp, get_contract_address};
    use wadray::{RAY_PERCENT, WAD_ONE, Wad};

    //
    // Constants
    //

    pub const ETH_INIT_PRICE: u128 = 1888 * WAD_ONE; // 1888 (Wad)
    pub const WBTC_INIT_PRICE: u128 = 20000 * WAD_ONE; // 20_000 (Wad)
    pub const LORDS_INIT_PRICE: u128 = 100 * WAD_ONE; // 100 (wad)

    pub const UPDATE_FREQUENCY: u64 = 30 * 60; // 30 minutes
    pub const FRESHNESS: u64 = 30 * 60; // 30 minutes
    pub const EPSILON: u128 = 3 * RAY_PERCENT; // 3% (ray)
    pub const EKUBO_TWAP_DURATION: u64 = 6 * 60 * 60; // 6 hours
    // Arbitrary non-oracle pool parameters for reference pools
    pub const REF_POOL_TICK_SPACING: u128 = 200;
    pub const REF_POOL_EXTENSION: ContractAddress = 'ref pool ext'.try_into().unwrap();
    pub const REF_POOL_LIQUIDITY: u128 = 1000000000000000000;

    pub const TWO_POW_128: u256 = 0x100000000000000000000000000000000;
    pub const TWO_POW_64: u256 = 0x10000000000000000;

    //
    // Standardized per-class guard parameter sets (the shipped values, `core_deployment`)
    //

    pub fn std_independent_guard() -> GuardParams {
        GuardParams {
            up_speed_limit: (25 * RAY_PERCENT).into(),
            down_speed_limit: (25 * RAY_PERCENT).into(),
            depth_band_ceiling: (36 * RAY_PERCENT).into(),
            depth_band_floor: (80 * RAY_PERCENT).into(),
            minimum_depth_band_intervals: 96,
            max_lookback_intervals: 48,
        }
    }

    pub fn std_native_guard() -> GuardParams {
        GuardParams {
            up_speed_limit: (50 * RAY_PERCENT).into(),
            down_speed_limit: (25 * RAY_PERCENT).into(),
            depth_band_ceiling: (38 * RAY_PERCENT).into(),
            depth_band_floor: (80 * RAY_PERCENT).into(),
            minimum_depth_band_intervals: 192,
            max_lookback_intervals: 48,
        }
    }

    //
    // Test config
    //

    #[derive(Copy, Drop)]
    pub struct SeerTestConfig {
        pub shrine: IShrineDispatcher,
        pub sentinel: ISentinelDispatcher,
        pub seer: ISeerDispatcher,
        // The Seer's embedded `IPriceGuard` surface
        pub guard: IPriceGuardDispatcher,
        pub ekubo: ContractAddress,
        pub independent: ContractAddress,
        pub native: ContractAddress,
        pub mock_pragma: IMockPragmaDispatcher,
        pub mock_ext: IMockEkuboOracleExtensionDispatcher,
        pub mock_core: IMockEkuboCoreDispatcher,
        pub eth: ContractAddress,
        pub wbtc: ContractAddress,
        pub lords: ContractAddress,
        pub quote_tokens: Span<ContractAddress>,
        pub classes: sentinel_utils::SentinelTestClasses,
    }

    //
    // Deployment helpers
    //

    pub fn deploy_seer(
        seer_class: Option<ContractClass>,
        shrine: ContractAddress,
        sentinel: ContractAddress,
        independent_adapter: ContractAddress,
        native_adapter: ContractAddress,
    ) -> ISeerDispatcher {
        let mut calldata: Array<felt252> = array![
            common::SEER_ADMIN.into(),
            shrine.into(),
            sentinel.into(),
            independent_adapter.into(),
            native_adapter.into(),
            UPDATE_FREQUENCY.into(),
        ];
        std_independent_guard().serialize(ref calldata);
        std_native_guard().serialize(ref calldata);

        let seer_class = seer_class.unwrap_or(*declare("seer").unwrap().contract_class());
        let (seer_addr, _) = seer_class.deploy(@calldata).expect('seer deploy failed');

        // Allow Seer to advance Shrine
        common::grant_role_for_address(shrine, shrine_roles::SEER, seer_addr);

        ISeerDispatcher { contract_address: seer_addr }
    }

    // Deploys the Independent oracle stack (mock pragma + mock extension + quote tokens +
    // pessimistic ekubo + independent adapter) and configures pair settings for each of
    // `yangs` (pair id resolved from the token symbol; Pragma mocks primed with
    // `init_prices` so the config probes pass). Classification is the caller's concern:
    // the Seer wires both class adapters at construction, after this stack exists.
    pub fn deploy_independent_stack(
        mut yangs: Span<ContractAddress>,
        mut init_prices: Span<Wad>,
        independent_class: Option<ContractClass>,
        ekubo_class: Option<ContractClass>,
        mock_pragma_class: Option<ContractClass>,
        mock_ekubo_class: Option<ContractClass>,
        token_class: Option<ContractClass>,
    ) -> (ContractAddress, IMockPragmaDispatcher, IMockEkuboOracleExtensionDispatcher, Span<ContractAddress>) {
        assert(yangs.len() == init_prices.len(), 'unequal len');

        let mock_pragma: IMockPragmaDispatcher = pragma_utils::mock_pragma_deploy(mock_pragma_class);
        let mock_ext: IMockEkuboOracleExtensionDispatcher = common::mock_ekubo_oracle_extension_deploy(
            mock_ekubo_class,
        );
        let quote_tokens: Span<ContractAddress> = common::quote_tokens(token_class);

        let mut ekubo_calldata: Array<felt252> = array![
            common::EKUBO_ADMIN.into(), mock_ext.contract_address.into(), EKUBO_TWAP_DURATION.into(),
        ];
        quote_tokens.serialize(ref ekubo_calldata);
        let ekubo_class = ekubo_class.unwrap_or(*declare("ekubo").unwrap().contract_class());
        let (ekubo, _) = ekubo_class.deploy(@ekubo_calldata).expect('ekubo deploy failed');

        let independent_calldata: Array<felt252> = array![
            common::SEER_ADMIN.into(),
            mock_pragma.contract_address.into(),
            mock_pragma.contract_address.into(),
            ekubo.into(),
            FRESHNESS.into(),
            EPSILON.into(),
        ];
        let independent_class = independent_class.unwrap_or(*declare("independent_oracle").unwrap().contract_class());
        let (independent, _) = independent_class.deploy(@independent_calldata).expect('independent deploy failed');

        let independent_oracle = IIndependentOracleDispatcher { contract_address: independent };
        let now: u64 = get_block_timestamp();
        for yang in yangs {
            let init_price: Wad = *init_prices.pop_front().unwrap();
            pragma_utils::mock_valid_price_update(mock_pragma, *yang, init_price, now);

            let pair_settings = PairSettings {
                pair_id: pragma_utils::get_pair_id_for_yang(*yang),
                aggregation_mode: AggregationMode::Median,
                sources: pragma_utils::SOURCES_THRESHOLD,
            };
            cheat_caller_address(independent, common::SEER_ADMIN, CheatSpan::TargetCalls(1));
            independent_oracle.set_pair_settings(*yang, pair_settings);
        }

        (independent, mock_pragma, mock_ext, quote_tokens)
    }

    pub fn classify_independent(seer: ISeerDispatcher, mut yangs: Span<ContractAddress>) {
        for yang in yangs {
            cheat_caller_address(seer.contract_address, common::SEER_ADMIN, CheatSpan::TargetCalls(1));
            seer.set_yang_oracle_class(*yang, YangOracleClass::Independent);
        }
    }

    // Deploys the Native oracle stack against `ekubo`: a mock Ekubo Core and a mock oracle
    // token; reference-pool config and classification are the caller's concern
    pub fn deploy_native_stack(
        ekubo: ContractAddress, token_class: Option<ContractClass>,
    ) -> (ContractAddress, IMockEkuboCoreDispatcher) {
        let mock_core_class = *declare("mock_ekubo_core").unwrap().contract_class();
        let (mock_core_addr, _) = mock_core_class.deploy(@array![]).expect('mock core deploy failed');

        let ekubo_token: ContractAddress = common::deploy_token(
            'Ekubo', 'EKUBO', 18, (1000 * WAD_ONE).into(), common::ADMIN, token_class,
        );
        let native_class = *declare("native_oracle").unwrap().contract_class();
        let native_calldata: Array<felt252> = array![
            common::SEER_ADMIN.into(), mock_core_addr.into(), ekubo.into(), ekubo_token.into(),
        ];
        let (native, _) = native_class.deploy(@native_calldata).expect('native deploy failed');

        // fetch is role-gated: bootstrap_native_liveness drives it directly as the Seer would
        common::grant_role_for_address(
            native, opus::external::roles::native_oracle_roles::FETCH, get_contract_address(),
        );

        (native, IMockEkuboCoreDispatcher { contract_address: mock_core_addr })
    }

    // Refreshes the Pragma mock and the Ekubo extension legs for `yang` at `price` (fresh
    // timestamp, agreeing sources), resolving all mock handles from the Seer's live wiring.
    // Useful for fixtures that only hold the Seer (e.g. the Purger's), and mirrors the
    // oracle-synchronized price moves of the retired v1 fixtures.
    pub fn refresh_independent_feeds(seer: ISeerDispatcher, yang: ContractAddress, price: Wad) {
        let independent = IIndependentOracleDispatcher {
            contract_address: seer.get_class_adapter(YangOracleClass::Independent),
        };
        let mock_pragma = IMockPragmaDispatcher { contract_address: independent.get_spot_oracle() };
        pragma_utils::mock_valid_price_update(mock_pragma, yang, price, get_block_timestamp());

        let ekubo = IEkuboOracleAdapterDispatcher { contract_address: independent.get_ekubo_oracle() };
        let mock_ext = IMockEkuboOracleExtensionDispatcher { contract_address: ekubo.get_oracle_extension() };
        let base_decimals: u8 = common::erc20(yang).decimals();
        let mut quote_tokens: Array<ContractAddress> = Default::default();
        let mut prices: Array<u256> = Default::default();
        for info in ekubo.get_quote_tokens() {
            quote_tokens.append(*info.address);
            prices.append(wad_to_x128(price, base_decimals, *info.decimals));
        }
        set_next_ekubo_prices(mock_ext, yang, quote_tokens.span(), prices.span());
    }

    // Full deployment: shrine + sentinel with ETH/WBTC gates, a LORDS yang (18 decimals),
    // mocks (pragma, ekubo extension, ekubo core), one pessimistic ekubo oracle, both class
    // adapters and a wired seer. ETH and WBTC are Independent; LORDS is Native with a
    // LORDS/DAI reference pool and bootstrapped (sustained) liveness.
    pub fn deploy_full() -> SeerTestConfig {
        let classes = sentinel_utils::declare_contracts();
        let sentinel_utils::SentinelTestConfig {
            sentinel, shrine, yangs, ..,
        } = sentinel_utils::deploy_sentinel_with_gates(Option::Some(classes));
        let eth: ContractAddress = *yangs.at(0);
        let wbtc: ContractAddress = *yangs.at(1);

        // Add an 18-decimal Native yang
        let lords: ContractAddress = common::deploy_token(
            'Lords', 'LORDS', 18, (1000 * WAD_ONE).into(), common::SENTINEL_ADMIN, classes.token,
        );
        let lords_params = common::YangParams {
            address: lords,
            threshold: common::YANG1_THRESHOLD,
            base_rate: common::YANG1_BASE_RATE,
            start_price: LORDS_INIT_PRICE,
        };
        sentinel_utils::deploy_gate_and_add_yang(
            shrine, sentinel, classes.gate, lords, sentinel_utils::ETH_ASSET_MAX, lords_params,
        );

        // Oracle stacks first: the Seer wires both class adapters at construction
        let (independent, mock_pragma, mock_ext, quote_tokens) = deploy_independent_stack(
            array![eth, wbtc].span(),
            array![ETH_INIT_PRICE.into(), WBTC_INIT_PRICE.into()].span(),
            Option::None,
            Option::None,
            Option::None,
            Option::None,
            classes.token,
        );
        let ekubo: ContractAddress = IIndependentOracleDispatcher { contract_address: independent }.get_ekubo_oracle();
        let (native, mock_core) = deploy_native_stack(ekubo, classes.token);

        let seer: ISeerDispatcher = deploy_seer(
            Option::None, shrine.contract_address, sentinel.contract_address, independent, native,
        );
        common::grant_role_for_address(
            native, opus::external::roles::native_oracle_roles::FETCH, seer.contract_address,
        );

        classify_independent(seer, array![eth, wbtc].span());
        cheat_caller_address(seer.contract_address, common::SEER_ADMIN, CheatSpan::TargetCalls(1));
        seer.set_yang_oracle_class(lords, YangOracleClass::Native);

        let cfg = SeerTestConfig {
            shrine,
            sentinel,
            seer,
            guard: IPriceGuardDispatcher { contract_address: seer.contract_address },
            ekubo,
            independent,
            native,
            mock_pragma,
            mock_ext,
            mock_core,
            eth,
            wbtc,
            lords,
            quote_tokens,
            classes,
        };

        // Market init: extension prices agreeing with Pragma for the Independents, and a
        // live, agreeing LORDS market
        set_ekubo_prices(cfg, eth, ETH_INIT_PRICE.into());
        set_ekubo_prices(cfg, wbtc, WBTC_INIT_PRICE.into());
        set_lords_market(cfg, LORDS_INIT_PRICE.into());
        mock_core.set_pool_liquidity(lords_ref_pool(cfg), REF_POOL_LIQUIDITY);

        // Native per-asset config: LORDS/DAI reference pool (DAI is the first quote token),
        // configured after market init — set_reference_pool probes pool liquidity and price
        let native_oracle = INativeOracleDispatcher { contract_address: native };
        cheat_caller_address(native, common::SEER_ADMIN, CheatSpan::TargetCalls(1));
        native_oracle
            .set_reference_pool(
                lords, ReferencePool { pool_key: lords_ref_pool(cfg), minimum_liquidity: REF_POOL_LIQUIDITY },
            );

        // Bootstrap sustained liveness for LORDS: eight periodic live observations, 6h apart
        bootstrap_native_liveness(cfg, lords);

        cfg
    }

    //
    // Market helpers
    //

    pub fn sorted_pool_tokens(a: ContractAddress, b: ContractAddress) -> (ContractAddress, ContractAddress) {
        let a_val: u256 = Into::<ContractAddress, felt252>::into(a).into();
        let b_val: u256 = Into::<ContractAddress, felt252>::into(b).into();
        if a_val < b_val {
            (a, b)
        } else {
            (b, a)
        }
    }

    pub fn lords_ref_pool(cfg: SeerTestConfig) -> PoolKey {
        let dai: ContractAddress = *cfg.quote_tokens.at(0);
        let (token0, token1) = sorted_pool_tokens(cfg.lords, dai);
        PoolKey { token0, token1, fee: 0, tick_spacing: REF_POOL_TICK_SPACING, extension: REF_POOL_EXTENSION }
    }

    // Inverse of opus::utils::math::convert_ekubo_oracle_price_to_wad
    pub fn wad_to_x128(price: Wad, base_decimals: u8, quote_decimals: u8) -> u256 {
        let price_u256: u256 = price.into();
        if quote_decimals <= base_decimals {
            let scale: u256 = 10_u128.pow((base_decimals - quote_decimals).into()).into();
            price_u256 * TWO_POW_128 / (WAD_ONE.into() * scale)
        } else {
            let scale: u256 = 10_u128.pow((quote_decimals - base_decimals).into()).into();
            price_u256 * TWO_POW_128 * scale / WAD_ONE.into()
        }
    }

    // Sets the same wad price for `asset` against all three quote tokens in the extension
    // mock's period-less map (read by every TWAP duration)
    pub fn set_ekubo_prices(cfg: SeerTestConfig, asset: ContractAddress, price: Wad) {
        let base_decimals: u8 = common::erc20(asset).decimals();
        let mut prices: Array<u256> = Default::default();
        for quote in cfg.quote_tokens {
            let quote_decimals: u8 = common::erc20(*quote).decimals();
            prices.append(wad_to_x128(price, base_decimals, quote_decimals));
        }
        set_next_ekubo_prices(cfg.mock_ext, asset, cfg.quote_tokens, prices.span());
    }

    // sqrt_ratio such that squaring and shifting right by 128 reproduces `ratio_x128`
    // (up to truncation of the integer square root, relative error ~2^-64)
    pub fn sqrt_ratio_from_x128(ratio_x128: u256) -> u256 {
        let root: u128 = Sqrt::sqrt(ratio_x128);
        Into::<u128, u256>::into(root) * TWO_POW_64
    }

    // Sets the LORDS reference pool spot to `price` (wad, LORDS in DAI terms),
    // respecting the pool's token ordering
    pub fn set_ref_pool_price(cfg: SeerTestConfig, price: Wad) {
        let pool: PoolKey = lords_ref_pool(cfg);
        let ratio_x128: u256 = if pool.token0 == cfg.lords {
            wad_to_x128(price, 18, 18)
        } else {
            // pool price is token1/token0 = LORDS raw per DAI raw: the inverse price
            let inverse: Wad = (WAD_ONE.into()) / price;
            wad_to_x128(inverse, 18, 18)
        };
        cfg.mock_core.set_pool_price(pool, sqrt_ratio_from_x128(ratio_x128));
    }

    // Extension prices + reference pool agree at `price`
    pub fn set_lords_market(cfg: SeerTestConfig, price: Wad) {
        set_ekubo_prices(cfg, cfg.lords, price);
        set_ref_pool_price(cfg, price);
    }

    // Refreshes the Pragma mock for `yang` at the current timestamp and aligns the
    // extension prices, so the Independent adapter sees agreeing sources
    pub fn refresh_independent(cfg: SeerTestConfig, yang: ContractAddress, price: Wad) {
        pragma_utils::mock_valid_price_update(cfg.mock_pragma, yang, price, get_block_timestamp());
        set_ekubo_prices(cfg, yang, price);
    }

    // Eight periodic live observations, 6h (12 intervals) apart; leaves the asset's
    // live-market check sustained
    pub fn bootstrap_native_liveness(cfg: SeerTestConfig, asset: ContractAddress) {
        let native = IClassOracleDispatcher { contract_address: cfg.native };
        let mut i: u8 = 0;
        while i != REQUIRED_LIVE_OBS {
            common::advance_intervals(12);
            let result = native.fetch(asset);
            assert(result.is_ok(), 'liveness bootstrap fetch');
            i += 1;
        }
    }
}
