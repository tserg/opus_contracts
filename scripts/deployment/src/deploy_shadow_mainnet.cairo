use deployment::{core_deployment, mock_deployment, utils};
use opus::external::roles::{independent_adapter_roles, native_adapter_roles};
use opus::types::YangAdapterClass;
use opus::types::pragma::PairSettings;
use scripts::{addresses, constants};
use sncast_std::DisplayContractAddress;
use starknet::ContractAddress;

// Deploys the oracle stack on mainnet beside the live one, with its Seer wired to a shadow of the Shrine: the stack
// reads the deployed Shrine, Sentinel, Pragma and Ekubo, and its updates report the prices they would store in
// `ShadowYangPriceUpdated` events instead of storing them. Nothing here holds a role on the Shrine or writes to it.
//
// The account that runs this is the admin of every contract it deploys. The `ekubo` oracle and both adapters are the
// production contracts and can be kept for the migration, with the liveness observations and TWAP readings they
// have accumulated; the Seer cannot, as its Shrine is fixed at construction.
//
// The setters probe the live sources, so the script fails where the production configuration would: at a quote
// token without a pool with liquidity, or at a pair or an Ekubo leg that does not answer. Rehearse it on a fork.
fn main() {
    let admin: ContractAddress = addresses::mainnet::ADMIN;

    println!("Deploying contracts");

    let shadow_shrine: ContractAddress = mock_deployment::deploy_shadow_shrine(addresses::mainnet::SHRINE);

    let quote_tokens: Span<ContractAddress> = array![
        addresses::mainnet::DAI, addresses::mainnet::USDC, addresses::mainnet::USDT,
    ]
        .span();
    let ekubo: ContractAddress = core_deployment::deploy_ekubo(
        admin, addresses::mainnet::EKUBO_ORACLE_EXTENSION, addresses::mainnet::EKUBO_CORE, quote_tokens,
    );
    let independent: ContractAddress = core_deployment::deploy_independent_adapter(
        admin,
        addresses::mainnet::PRAGMA_SPOT_ORACLE,
        addresses::mainnet::PRAGMA_TWAP_ORACLE,
        ekubo,
        constants::PRAGMA_FRESHNESS_THRESHOLD,
        constants::PRAGMA_SOURCES_THRESHOLD,
        constants::INDEPENDENT_EPSILON,
    );
    let native: ContractAddress = core_deployment::deploy_native_adapter(
        admin, addresses::mainnet::EKUBO_CORE, ekubo, addresses::mainnet::EKUBO_TOKEN,
    );
    let seer: ContractAddress = core_deployment::deploy_seer(
        admin, shadow_shrine, addresses::mainnet::SENTINEL, independent, native,
    );

    println!("Setting up roles");

    utils::grant_role(independent, seer, independent_adapter_roles::FETCH, "IND -> SHADOW SEER");
    utils::grant_role(native, seer, native_adapter_roles::FETCH, "NAT -> SHADOW SEER");

    println!("Configuring the Independent adapter");

    let independent_assets: Span<(ContractAddress, PairSettings)> = array![
        (addresses::ETH, constants::PRAGMA_ETH_PAIR_SETTINGS),
        (addresses::STRK, constants::PRAGMA_STRK_PAIR_SETTINGS),
        (addresses::mainnet::WBTC, constants::PRAGMA_WBTC_PAIR_SETTINGS),
        (addresses::mainnet::WSTETH, constants::PRAGMA_WSTETH_PAIR_SETTINGS),
        (addresses::mainnet::WSTETH_CANONICAL, constants::PRAGMA_WSTETH_PAIR_SETTINGS),
        (addresses::mainnet::XSTRK, constants::PRAGMA_XSTRK_PAIR_SETTINGS),
        (addresses::mainnet::SSTRK, constants::PRAGMA_SSTRK_PAIR_SETTINGS),
        (addresses::mainnet::TBTC_TOKEN, constants::PRAGMA_TBTC_PAIR_SETTINGS),
        (addresses::mainnet::SOLVBTC_TOKEN, constants::PRAGMA_SOLVBTC_PAIR_SETTINGS),
        (addresses::mainnet::LBTC_TOKEN, constants::PRAGMA_LBTC_PAIR_SETTINGS),
        (addresses::mainnet::UNIBTC_TOKEN, constants::PRAGMA_UNIBTC_PAIR_SETTINGS),
        (addresses::mainnet::XWBTC_TOKEN, constants::PRAGMA_XWBTC_PAIR_SETTINGS),
        (addresses::mainnet::XTBTC_TOKEN, constants::PRAGMA_XTBTC_PAIR_SETTINGS),
        (addresses::mainnet::XLBTC_TOKEN, constants::PRAGMA_XLBTC_PAIR_SETTINGS),
        (addresses::mainnet::XSBTC_TOKEN, constants::PRAGMA_XSBTC_PAIR_SETTINGS),
    ]
        .span();
    for entry in independent_assets {
        let (asset, pair_settings): (ContractAddress, PairSettings) = *entry;
        utils::set_pair_settings_for_oracle(independent, asset, pair_settings);
        println!("Pair settings set: {}", asset);
    }

    println!("Configuring the Native adapter");

    // EKUBO is the extension's oracle token and needs no reference pool. A pinned pool attests a live market only
    // after eight observations six hours apart, so LORDS and SURVIVOR price with the upside frozen for the first
    // 42 hours
    utils::set_reference_pool(
        native,
        addresses::mainnet::LORDS_TOKEN,
        constants::LORDS_REFERENCE_POOL,
        constants::LORDS_REFERENCE_POOL_MINIMUM_LIQUIDITY,
        "LORDS/ETH",
    );
    utils::set_reference_pool(
        native,
        addresses::mainnet::SURVIVOR_TOKEN,
        constants::SURVIVOR_REFERENCE_POOL,
        constants::SURVIVOR_REFERENCE_POOL_MINIMUM_LIQUIDITY,
        "SURVIVOR/USDC",
    );

    println!("Classing yangs");

    for entry in independent_assets {
        let (asset, _): (ContractAddress, PairSettings) = *entry;
        utils::set_yang_adapter_class(seer, asset, YangAdapterClass::Independent, "Independent");
    }

    let native_assets: Span<ContractAddress> = array![
        addresses::mainnet::EKUBO_TOKEN, addresses::mainnet::LORDS_TOKEN, addresses::mainnet::SURVIVOR_TOKEN,
    ]
        .span();
    for asset in native_assets {
        utils::set_yang_adapter_class(seer, *asset, YangAdapterClass::Native, "Native");
    }

    println!("-------------------------------------------------\n");
    println!("Shadow deployment complete");
    println!("Shadow Shrine: {}", shadow_shrine);
    println!("Ekubo oracle: {}", ekubo);
    println!("Independent adapter: {}", independent);
    println!("Native adapter: {}", native);
    println!("Shadow Seer: {}", seer);
    println!("Send `execute_task` to the shadow Seer and read `ShadowYangPriceUpdated` on the shadow Shrine");
}
