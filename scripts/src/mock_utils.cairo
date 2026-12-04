use core::num::traits::Pow;
use opus::constants::PRAGMA_DECIMALS;
use opus::utils::ekubo_oracle_adapter::ekubo_oracle_adapter_component::oracle_pool_key;
use scripts::constants::{MAX_FEE, PRAGMA_SOURCES_THRESHOLD};
use sncast_std::{DisplayContractAddress, FeeSettings, FeeSettingsTrait, call, invoke};
use starknet::ContractAddress;
use wadray::WAD_ONE;

const TWO_POW_128: u256 = 0x100000000000000000000000000000000;
// Any non-zero liquidity: the Ekubo oracle only checks that a quote token's oracle pool is not empty
const ORACLE_POOL_LIQUIDITY: u128 = WAD_ONE;

pub fn set_mock_pragma_prices(mock_pragma: ContractAddress, pair_ids: Span<felt252>, mut prices: Span<(u128, u128)>) {
    let fee_settings = FeeSettingsTrait::max_fee(MAX_FEE);

    let num_sources = PRAGMA_SOURCES_THRESHOLD + 1;

    for pair_id in pair_ids {
        let (spot_price, twap_price) = *prices.pop_front().unwrap();

        let _set_spot_price = invoke(
            mock_pragma,
            selector!("next_get_valid_data"),
            array![*pair_id, spot_price.into(), num_sources.into()],
            fee_settings,
            Option::None,
        )
            .expect('set spot price failed');

        let _set_twap_price = invoke(
            mock_pragma,
            selector!("next_calculate_twap"),
            array![*pair_id, twap_price.into(), PRAGMA_DECIMALS.into()],
            fee_settings,
            Option::None,
        )
            .expect('set twap price failed');
    }
    println!("Prices set for mock Pragma");
}

// Gives each of `quote_tokens`' oracle pools against `oracle_token` liquidity on the mock Ekubo Core, and prices
// the oracle token at one of each quote token at every duration on the mock extension: the Ekubo oracle probes
// both when its quote tokens are set
pub fn set_mock_ekubo_quote_pools(
    mock_ekubo_core: ContractAddress,
    mock_ekubo: ContractAddress,
    oracle_token: ContractAddress,
    quote_tokens: Span<ContractAddress>,
) {
    let fee_settings = FeeSettingsTrait::max_fee(MAX_FEE);
    let oracle_token_decimals: u8 = token_decimals(oracle_token);

    for quote_token in quote_tokens {
        let mut calldata: Array<felt252> = Default::default();
        oracle_pool_key(mock_ekubo, oracle_token, *quote_token).serialize(ref calldata);
        ORACLE_POOL_LIQUIDITY.serialize(ref calldata);
        let _set_liquidity = invoke(
            mock_ekubo_core, selector!("set_pool_liquidity"), calldata, fee_settings, Option::None,
        )
            .expect('set pool liquidity failed');

        let unit_price: u256 = wad_to_x128(WAD_ONE, oracle_token_decimals, token_decimals(*quote_token));
        set_mock_ekubo_price(mock_ekubo, oracle_token, *quote_token, unit_price, fee_settings);
    }
    println!("Quote pools set for mock Ekubo Core and oracle extension");
}

// Prices each of `assets` at its wad price in USD on the mock Ekubo oracle extension, at every
// duration: each asset's price in the oracle token carries its price, as the oracle token is worth
// one of each quote token
pub fn set_mock_ekubo_prices(
    mock_ekubo: ContractAddress, oracle_token: ContractAddress, assets: Span<ContractAddress>, mut prices: Span<u128>,
) {
    let fee_settings = FeeSettingsTrait::max_fee(MAX_FEE);
    let oracle_token_decimals: u8 = token_decimals(oracle_token);

    for asset in assets {
        let price: u256 = wad_to_x128(*prices.pop_front().unwrap(), token_decimals(*asset), oracle_token_decimals);
        set_mock_ekubo_price(mock_ekubo, *asset, oracle_token, price, fee_settings);
    }
    println!("Prices set for mock Ekubo oracle extension");
}

fn set_mock_ekubo_price(
    mock_ekubo: ContractAddress,
    base_token: ContractAddress,
    quote_token: ContractAddress,
    price: u256,
    fee_settings: FeeSettings,
) {
    let _set_price = invoke(
        mock_ekubo,
        selector!("next_get_price_x128_over_last"),
        array![base_token.into(), quote_token.into(), price.low.into(), price.high.into()],
        fee_settings,
        Option::None,
    )
        .expect('set ekubo price failed');
}

fn token_decimals(token: ContractAddress) -> u8 {
    let call_result = call(token, selector!("decimals"), array![]).expect('`decimals` failed');

    (*call_result.data.at(0)).try_into().unwrap()
}

// The extension's x128 price of one `base_decimals` token in `quote_decimals` tokens that converts back to
// `price` (wad), rounded up so that the conversion's floor division returns `price` exactly
fn wad_to_x128(price: u128, base_decimals: u8, quote_decimals: u8) -> u256 {
    let scale: u256 = if quote_decimals <= base_decimals {
        WAD_ONE.into() * 10_u256.pow((base_decimals - quote_decimals).into())
    } else {
        WAD_ONE.into() / 10_u256.pow((quote_decimals - base_decimals).into())
    };
    let n: u256 = price.into() * TWO_POW_128;

    (n + scale - 1) / scale
}
