use deployment::{core_deployment, mock_deployment, periphery_deployment, utils};
use opus::constants::{
    DAI_DECIMALS, ETH_USD_PAIR_ID, PRAGMA_DECIMALS, STRK_USD_PAIR_ID, USDC_DECIMALS, USDT_DECIMALS, WBTC_DECIMALS,
    WBTC_USD_PAIR_ID,
};
use opus::core::roles::{absorber_roles, seer_roles, sentinel_roles, shrine_roles};
use opus::external::roles::{independent_adapter_roles, native_adapter_roles};
use opus::types::YangAdapterClass;
use opus::utils::math::wad_to_fixed_point;
use scripts::{addresses, constants, mock_utils};
use sncast_std::{DisplayContractAddress, FeeSettingsTrait, invoke};
use starknet::{ClassHash, ContractAddress};


fn main() {
    let admin: ContractAddress = addresses::devnet::ADMIN;

    println!("Deploying contracts");

    // Core contracts that the oracle stack does not depend on
    let shrine: ContractAddress = core_deployment::deploy_shrine(admin);
    let flash_mint: ContractAddress = core_deployment::deploy_flash_mint(shrine);
    let sentinel: ContractAddress = core_deployment::deploy_sentinel(admin, shrine);

    // Deploy mocks
    println!("Deploying mocks");
    let mock_pragma: ContractAddress = mock_deployment::deploy_mock_pragma();
    let mock_ekubo_core: ContractAddress = mock_deployment::deploy_mock_ekubo_core();

    let erc20_mintable_class_hash: ClassHash = mock_deployment::declare_erc20_mintable();
    let usdc: ContractAddress = mock_deployment::deploy_erc20_mintable(
        erc20_mintable_class_hash, 'USD Coin', 'USDC', USDC_DECIMALS, constants::USDC_INITIAL_SUPPLY, admin,
    );
    let wbtc: ContractAddress = mock_deployment::deploy_erc20_mintable(
        erc20_mintable_class_hash, 'Wrapped BTC', 'WBTC', WBTC_DECIMALS, constants::WBTC_INITIAL_SUPPLY, admin,
    );
    // Stable quote tokens for the Ekubo oracle
    let dai: ContractAddress = mock_deployment::deploy_erc20_mintable(
        erc20_mintable_class_hash, 'Dai Stablecoin', 'DAI', DAI_DECIMALS, constants::DAI_INITIAL_SUPPLY, admin,
    );
    let usdt: ContractAddress = mock_deployment::deploy_erc20_mintable(
        erc20_mintable_class_hash, 'Tether USD', 'USDT', USDT_DECIMALS, constants::USDT_INITIAL_SUPPLY, admin,
    );
    // The oracle extension's oracle token: the Ekubo oracle composes its quotes through it,
    // and the Native adapter prices it without a reference pool
    let ekubo_token: ContractAddress = mock_deployment::deploy_erc20_mintable(
        erc20_mintable_class_hash, 'Ekubo', 'EKUBO', 18, constants::EKUBO_INITIAL_SUPPLY, admin,
    );
    let mock_ekubo_oracle_extension: ContractAddress = mock_deployment::deploy_mock_ekubo_oracle_extension(ekubo_token);
    // The Ekubo oracle probes each quote token's oracle pool on Ekubo Core, and the oracle token's price in
    // it, when it is deployed
    let quote_tokens: Span<ContractAddress> = array![dai, usdc, usdt].span();
    mock_utils::set_mock_ekubo_quote_pools(mock_ekubo_core, mock_ekubo_oracle_extension, ekubo_token, quote_tokens);

    // Oracles (before the Seer: its constructor wires both class adapters)
    println!("Deploying oracles");
    let ekubo: ContractAddress = core_deployment::deploy_ekubo(
        admin, mock_ekubo_oracle_extension, mock_ekubo_core, quote_tokens,
    );
    let independent: ContractAddress = core_deployment::deploy_independent_adapter(
        admin,
        mock_pragma,
        mock_pragma,
        ekubo,
        constants::PRAGMA_FRESHNESS_THRESHOLD,
        constants::PRAGMA_SOURCES_THRESHOLD,
        constants::INDEPENDENT_EPSILON,
    );
    let native: ContractAddress = core_deployment::deploy_native_adapter(admin, mock_ekubo_core, ekubo, ekubo_token);

    // Remaining core contracts
    let seer: ContractAddress = core_deployment::deploy_seer(admin, shrine, sentinel, independent, native);
    let abbot: ContractAddress = core_deployment::deploy_abbot(shrine, sentinel);
    let absorber: ContractAddress = core_deployment::deploy_absorber(admin, shrine, sentinel);
    let purger: ContractAddress = core_deployment::deploy_purger(admin, shrine, sentinel, absorber, seer);
    let allocator: ContractAddress = core_deployment::deploy_allocator(admin);
    let equalizer: ContractAddress = core_deployment::deploy_equalizer(admin, shrine, allocator);
    let caretaker: ContractAddress = core_deployment::deploy_caretaker(admin, shrine, abbot, sentinel, equalizer);
    let controller: ContractAddress = core_deployment::deploy_controller(admin, shrine);

    // Deploy transmuter
    let usdc_transmuter_restricted: ContractAddress = core_deployment::deploy_transmuter_restricted(
        admin, shrine, usdc, admin, constants::USDC_TRANSMUTER_RESTRICTED_DEBT_CEILING,
    );

    // Deploy gates
    println!("Deploying Gates");
    let gate_class_hash: ClassHash = core_deployment::declare_gate();
    let eth: ContractAddress = addresses::ETH;
    let strk: ContractAddress = addresses::STRK;

    let eth_gate: ContractAddress = core_deployment::deploy_gate(gate_class_hash, shrine, eth, sentinel, "ETH");
    let wbtc_gate: ContractAddress = core_deployment::deploy_gate(gate_class_hash, shrine, wbtc, sentinel, "WBTC");
    let strk_gate: ContractAddress = core_deployment::deploy_gate(gate_class_hash, shrine, strk, sentinel, "STRK");

    // Grant roles
    println!("Setting up roles");

    utils::grant_role(absorber, purger, absorber_roles::PURGER, "ABS -> PU");

    utils::grant_role(sentinel, abbot, sentinel_roles::ABBOT, "SE -> ABB");
    utils::grant_role(sentinel, purger, sentinel_roles::PURGER, "SE -> PU");
    utils::grant_role(sentinel, caretaker, sentinel_roles::CARETAKER, "SE -> CA");
    utils::grant_role(seer, purger, seer_roles::PURGER, "SEER -> PU");
    utils::grant_role(seer, admin, seer_roles::KEEPER, "SEER -> KEEPER");
    utils::grant_role(independent, seer, independent_adapter_roles::FETCH, "IND -> SEER");
    utils::grant_role(native, seer, native_adapter_roles::FETCH, "NAT -> SEER");
    utils::grant_role(shrine, abbot, shrine_roles::ABBOT, "SHR -> ABB");
    utils::grant_role(shrine, caretaker, shrine_roles::CARETAKER, "SHR -> CA");
    utils::grant_role(shrine, controller, shrine_roles::CONTROLLER, "SHR -> CTR");
    utils::grant_role(shrine, equalizer, shrine_roles::EQUALIZER, "SHR -> EQ");
    utils::grant_role(shrine, flash_mint, shrine_roles::FLASH_MINT, "SHR -> FM");
    utils::grant_role(shrine, purger, shrine_roles::PURGER, "SHR -> PU");
    utils::grant_role(shrine, seer, shrine_roles::SEER, "SHR -> SEER");
    utils::grant_role(shrine, sentinel, shrine_roles::SENTINEL, "SHR -> SE");
    utils::grant_role(shrine, usdc_transmuter_restricted, shrine_roles::TRANSMUTER, "SHR -> TR[USDC]");

    // Adding ETH and STRK yangs
    println!("Setting up Shrine");

    utils::add_yang_to_sentinel(
        sentinel,
        eth,
        eth_gate,
        "ETH",
        constants::INITIAL_ETH_AMT,
        constants::INITIAL_ETH_ASSET_MAX,
        constants::INITIAL_ETH_THRESHOLD,
        constants::INITIAL_ETH_PRICE,
        constants::INITIAL_ETH_BASE_RATE,
    );

    utils::add_yang_to_sentinel(
        sentinel,
        wbtc,
        wbtc_gate,
        "WBTC",
        constants::INITIAL_WBTC_AMT,
        constants::INITIAL_WBTC_ASSET_MAX,
        constants::INITIAL_WBTC_THRESHOLD,
        constants::INITIAL_WBTC_PRICE,
        constants::INITIAL_WBTC_BASE_RATE,
    );

    utils::add_yang_to_sentinel(
        sentinel,
        strk,
        strk_gate,
        "STRK",
        constants::INITIAL_STRK_AMT,
        constants::INITIAL_STRK_ASSET_MAX,
        constants::INITIAL_STRK_THRESHOLD,
        constants::INITIAL_STRK_PRICE,
        constants::INITIAL_STRK_BASE_RATE,
    );

    // Classing caches each yang's gate from the Sentinel, so it follows `add_yang`
    utils::set_yang_adapter_class(seer, eth, YangAdapterClass::Independent, "ETH");
    utils::set_yang_adapter_class(seer, wbtc, YangAdapterClass::Independent, "WBTC");
    utils::set_yang_adapter_class(seer, strk, YangAdapterClass::Independent, "STRK");

    // Set up debt ceiling and minimum trove value in Shrine
    let debt_ceiling: u128 = constants::INITIAL_DEBT_CEILING;
    let _set_debt_ceiling = invoke(
        shrine,
        selector!("set_debt_ceiling"),
        array![debt_ceiling.into()],
        FeeSettingsTrait::max_fee(constants::MAX_FEE),
        Option::None,
    )
        .expect('set debt ceiling failed');

    println!("Debt ceiling set: {}", debt_ceiling);

    let minimum_trove_value: u128 = constants::MINIMUM_TROVE_VALUE;
    let _set_minimum_trove_value = invoke(
        shrine,
        selector!("set_minimum_trove_value"),
        array![minimum_trove_value.into()],
        FeeSettingsTrait::max_fee(constants::MAX_FEE),
        Option::None,
    )
        .expect('set minimum trove value failed');

    println!("Minimum trove value set: {}", minimum_trove_value);

    // Set up mock oracles: prices must be in place before `set_pair_settings`, whose
    // sanity probes read the Pragma spot and TWAP feeds and the asset's Ekubo leg
    println!("Setting up mock oracles");
    let eth_pragma_price: u128 = wad_to_fixed_point(constants::INITIAL_ETH_PRICE.into(), PRAGMA_DECIMALS);
    let strk_pragma_price: u128 = wad_to_fixed_point(constants::INITIAL_STRK_PRICE.into(), PRAGMA_DECIMALS);
    let wbtc_pragma_price: u128 = wad_to_fixed_point(constants::INITIAL_WBTC_PRICE.into(), PRAGMA_DECIMALS);

    mock_utils::set_mock_pragma_prices(
        mock_pragma,
        array![ETH_USD_PAIR_ID, STRK_USD_PAIR_ID, WBTC_USD_PAIR_ID].span(),
        array![
            (eth_pragma_price, eth_pragma_price),
            (strk_pragma_price, strk_pragma_price),
            (wbtc_pragma_price, wbtc_pragma_price),
        ]
            .span(),
    );
    mock_utils::set_mock_ekubo_prices(
        mock_ekubo_oracle_extension,
        ekubo_token,
        array![eth, wbtc, strk].span(),
        array![constants::INITIAL_ETH_PRICE, constants::INITIAL_WBTC_PRICE, constants::INITIAL_STRK_PRICE].span(),
    );

    // Set up the Independent adapter's per-asset pair settings (the global epsilon is
    // constructor-set; the Ekubo legs stay at the initial prices, so a Pragma price more
    // than epsilon away from them takes the guarded dissent path: a fall moves one down
    // step per stored price, and a rise is held while the yang's window holds no memory)
    println!("Setting up oracles");
    utils::set_pair_settings_for_oracle(independent, eth, constants::PRAGMA_ETH_PAIR_SETTINGS);
    utils::set_pair_settings_for_oracle(independent, wbtc, constants::PRAGMA_WBTC_PAIR_SETTINGS);
    utils::set_pair_settings_for_oracle(independent, strk, constants::PRAGMA_STRK_PAIR_SETTINGS);

    // Peripheral deployment
    println!("Deploying periphery contracts");
    let frontend_data_provider: ContractAddress = periphery_deployment::deploy_frontend_data_provider(
        Option::None, admin, shrine, sentinel, abbot, purger,
    );

    // Transmute initial amount
    let transmute_amt: u128 = 250000000000; // 250,000 (10**6)
    let _approve_usdc = invoke(
        usdc,
        selector!("approve"),
        array![usdc_transmuter_restricted.into(), transmute_amt.into(), 0],
        FeeSettingsTrait::max_fee(constants::MAX_FEE),
        Option::None,
    )
        .expect('approve USDC failed');
    let _transmute = invoke(
        usdc_transmuter_restricted,
        selector!("transmute"),
        array![transmute_amt.into()],
        FeeSettingsTrait::max_fee(constants::MAX_FEE),
        Option::None,
    )
        .expect('transmute failed');

    println!("Transmuted {} USDC for CASH", transmute_amt);

    // Print summary table of deployed contracts
    println!("-------------------------------------------------\n");
    println!("Deployed addresses");
    println!("Abbot: {}", abbot);
    println!("Absorber: {}", absorber);
    println!("Allocator: {}", allocator);
    println!("Caretaker: {}", caretaker);
    println!("Controller: {}", controller);
    println!("Ekubo: {}", ekubo);
    println!("Equalizer: {}", equalizer);
    println!("Flash Mint: {}", flash_mint);
    println!("Frontend Data Provider: {}", frontend_data_provider);
    println!("Gate[ETH]: {}", eth_gate);
    println!("Gate[STRK]: {}", strk_gate);
    println!("Gate[WBTC]: {}", wbtc_gate);
    println!("Independent Adapter: {}", independent);
    println!("Mock Ekubo Oracle Extension: {}", mock_ekubo_oracle_extension);
    println!("Mock Pragma: {}", mock_pragma);
    println!("Purger: {}", purger);
    println!("Seer: {}", seer);
    println!("Sentinel: {}", sentinel);
    println!("Shrine: {}", shrine);
    println!("Token[DAI]: {}", dai);
    println!("Token[USDC]: {}", usdc);
    println!("Token[USDT]: {}", usdt);
    println!("Token[WBTC]: {}", wbtc);
    println!("Transmuter[USDC] (Restricted): {}", usdc_transmuter_restricted);
}
