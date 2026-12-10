use scripts::addresses;
use scripts::constants::MAX_FEE;
use sncast_std::{DeclareResultTrait, DisplayClassHash, DisplayContractAddress, FeeSettingsTrait, declare, deploy};
use starknet::{ClassHash, ContractAddress};
use wadray::{RAY_ONE, RAY_PERCENT};

// Constants for Controller
const P_GAIN: u128 = 100000000000000000000000000000;
const I_GAIN: u128 = 0;
const ALPHA_P: u8 = 3;
const BETA_P: u8 = 8;
const ALPHA_I: u8 = 1;
const BETA_I: u8 = 2;

// Constants for Ekubo oracle
const EKUBO_TWAP_DURATION: u64 = 6 * 60 * 60; // 6 hours (TWAP window)

// Constants for Receptor
const RECEPTOR_UPDATE_FREQUENCY: u64 = 1000;
const RECEPTOR_TWAP_DURATION: u64 = 10800; // 3 hours

// Standardized per-class guard params for the Seer's price guard. The depth band windows set
// the ceiling-pinned drift of the trailing average: per window it grows by e^x with
// x = (1 + ceiling) x (1 - e^-x), i.e. x1.38/day at 96 intervals for +36% and x1.19/day at
// 192 intervals for +38% once the window holds the ramp (verified against the guard)
const INDEPENDENT_GUARD_UP_SPEED_LIMIT: u128 = 25 * RAY_PERCENT; // 25% / interval (ray)
const INDEPENDENT_GUARD_DEPTH_BAND_CEILING: u128 = 36 * RAY_PERCENT; // +36% (ray)
const INDEPENDENT_GUARD_MINIMUM_DEPTH_BAND_INTERVALS: u64 = 96; // 2 days of 30-min intervals
const NATIVE_GUARD_UP_SPEED_LIMIT: u128 = 50 * RAY_PERCENT; // 50% / interval (ray)
const NATIVE_GUARD_DEPTH_BAND_CEILING: u128 = 38 * RAY_PERCENT; // +38% (ray)
const NATIVE_GUARD_MINIMUM_DEPTH_BAND_INTERVALS: u64 = 192; // 4 days of 30-min intervals
const GUARD_DOWN_SPEED_LIMIT: u128 = 25 * RAY_PERCENT; // 25% per stored price, both classes (ray)
const GUARD_DEPTH_BAND_FLOOR: u128 = 80 * RAY_PERCENT; // -80%, both classes (ray)
const GUARD_MAX_LOOKBACK_INTERVALS: u64 = 96; // 2 days: the trailing average bridges a gap in stored prices this long

//
// Deployment helpers
//

pub fn deploy_shrine(admin: ContractAddress) -> ContractAddress {
    let declare_shrine = declare("shrine", FeeSettingsTrait::max_fee(MAX_FEE), Option::None)
        .expect('failed shrine declare');
    let shrine_calldata: Array<felt252> = array![admin.into(), 'Cash', 'CASH'];
    let deploy_shrine = deploy(
        *declare_shrine.class_hash(),
        shrine_calldata,
        Option::None,
        true,
        FeeSettingsTrait::max_fee(MAX_FEE),
        Option::None,
    )
        .expect('failed shrine deploy');

    deploy_shrine.contract_address
}

pub fn deploy_flash_mint(shrine: ContractAddress) -> ContractAddress {
    let declare_flash_mint = declare("flash_mint", FeeSettingsTrait::max_fee(MAX_FEE), Option::None)
        .expect('failed flash mint declare');

    let flash_mint_calldata: Array<felt252> = array![shrine.into()];
    let deploy_flash_mint = deploy(
        *declare_flash_mint.class_hash(),
        flash_mint_calldata,
        Option::None,
        true,
        FeeSettingsTrait::max_fee(MAX_FEE),
        Option::None,
    )
        .expect('failed flash mint deploy');

    deploy_flash_mint.contract_address
}

pub fn deploy_sentinel(admin: ContractAddress, shrine: ContractAddress) -> ContractAddress {
    let declare_sentinel = declare("sentinel", FeeSettingsTrait::max_fee(MAX_FEE), Option::None)
        .expect('failed sentinel declare');

    let sentinel_calldata: Array<felt252> = array![admin.into(), shrine.into()];
    let deploy_sentinel = deploy(
        *declare_sentinel.class_hash(),
        sentinel_calldata,
        Option::None,
        true,
        FeeSettingsTrait::max_fee(MAX_FEE),
        Option::None,
    )
        .expect('failed sentinel deploy');

    deploy_sentinel.contract_address
}

pub fn deploy_seer(
    admin: ContractAddress,
    shrine: ContractAddress,
    sentinel: ContractAddress,
    independent_adapter: ContractAddress,
    native_adapter: ContractAddress,
) -> ContractAddress {
    let declare_seer = declare("seer", FeeSettingsTrait::max_fee(MAX_FEE), Option::None).expect('failed seer declare');

    // each GuardParams flattens to 6 felts in struct order:
    // up_speed_limit, down_speed_limit, depth_band_ceiling, depth_band_floor,
    // minimum_depth_band_intervals, max_lookback_intervals
    let seer_calldata: Array<felt252> = array![
        admin.into(),
        shrine.into(),
        sentinel.into(),
        independent_adapter.into(),
        native_adapter.into(),
        // Independent guard params
        INDEPENDENT_GUARD_UP_SPEED_LIMIT.into(),
        GUARD_DOWN_SPEED_LIMIT.into(),
        INDEPENDENT_GUARD_DEPTH_BAND_CEILING.into(),
        GUARD_DEPTH_BAND_FLOOR.into(),
        INDEPENDENT_GUARD_MINIMUM_DEPTH_BAND_INTERVALS.into(),
        GUARD_MAX_LOOKBACK_INTERVALS.into(),
        // Native guard params
        NATIVE_GUARD_UP_SPEED_LIMIT.into(),
        GUARD_DOWN_SPEED_LIMIT.into(),
        NATIVE_GUARD_DEPTH_BAND_CEILING.into(),
        GUARD_DEPTH_BAND_FLOOR.into(),
        NATIVE_GUARD_MINIMUM_DEPTH_BAND_INTERVALS.into(),
        GUARD_MAX_LOOKBACK_INTERVALS.into(),
    ];
    let deploy_seer = deploy(
        *declare_seer.class_hash(), seer_calldata, Option::None, true, FeeSettingsTrait::max_fee(MAX_FEE), Option::None,
    )
        .expect('failed seer deploy');

    deploy_seer.contract_address
}

pub fn deploy_abbot(shrine: ContractAddress, sentinel: ContractAddress) -> ContractAddress {
    let declare_abbot = declare("abbot", FeeSettingsTrait::max_fee(MAX_FEE), Option::None)
        .expect('failed abbot declare');

    let abbot_calldata: Array<felt252> = array![shrine.into(), sentinel.into()];
    let deploy_abbot = deploy(
        *declare_abbot.class_hash(),
        abbot_calldata,
        Option::None,
        true,
        FeeSettingsTrait::max_fee(MAX_FEE),
        Option::None,
    )
        .expect('failed abbot deploy');

    deploy_abbot.contract_address
}

pub fn deploy_absorber(admin: ContractAddress, shrine: ContractAddress, sentinel: ContractAddress) -> ContractAddress {
    let declare_absorber = declare("absorber", FeeSettingsTrait::max_fee(MAX_FEE), Option::None)
        .expect('failed absorber declare');

    let absorber_calldata: Array<felt252> = array![admin.into(), shrine.into(), sentinel.into()];
    let deploy_absorber = deploy(
        *declare_absorber.class_hash(),
        absorber_calldata,
        Option::None,
        true,
        FeeSettingsTrait::max_fee(MAX_FEE),
        Option::None,
    )
        .expect('failed absorber deploy');

    deploy_absorber.contract_address
}

pub fn deploy_purger(
    admin: ContractAddress,
    shrine: ContractAddress,
    sentinel: ContractAddress,
    absorber: ContractAddress,
    seer: ContractAddress,
) -> ContractAddress {
    let declare_purger = declare("purger", FeeSettingsTrait::max_fee(MAX_FEE), Option::None)
        .expect('failed purger declare');

    let purger_calldata: Array<felt252> = array![
        admin.into(), shrine.into(), sentinel.into(), absorber.into(), seer.into(),
    ];
    let deploy_purger = deploy(
        *declare_purger.class_hash(),
        purger_calldata,
        Option::None,
        true,
        FeeSettingsTrait::max_fee(MAX_FEE),
        Option::None,
    )
        .expect('failed purger deploy');

    deploy_purger.contract_address
}

pub fn deploy_allocator(admin: ContractAddress) -> ContractAddress {
    let declare_allocator = declare("allocator", FeeSettingsTrait::max_fee(MAX_FEE), Option::None)
        .expect('failed allocator declare');

    let num_recipients: felt252 = 1;
    let allocator_calldata: Array<felt252> = array![
        admin.into(), num_recipients, admin.into(), num_recipients, RAY_ONE.into(),
    ];
    let deploy_allocator = deploy(
        *declare_allocator.class_hash(),
        allocator_calldata,
        Option::None,
        true,
        FeeSettingsTrait::max_fee(MAX_FEE),
        Option::None,
    )
        .expect('failed allocator deploy');

    deploy_allocator.contract_address
}

pub fn deploy_equalizer(
    admin: ContractAddress, shrine: ContractAddress, allocator: ContractAddress,
) -> ContractAddress {
    let declare_equalizer = declare("equalizer", FeeSettingsTrait::max_fee(MAX_FEE), Option::None)
        .expect('failed equalizer declare');

    let equalizer_calldata: Array<felt252> = array![admin.into(), shrine.into(), allocator.into()];
    let deploy_equalizer = deploy(
        *declare_equalizer.class_hash(),
        equalizer_calldata,
        Option::None,
        true,
        FeeSettingsTrait::max_fee(MAX_FEE),
        Option::None,
    )
        .expect('failed equalizer deploy');

    deploy_equalizer.contract_address
}

pub fn deploy_caretaker(
    admin: ContractAddress,
    shrine: ContractAddress,
    abbot: ContractAddress,
    sentinel: ContractAddress,
    equalizer: ContractAddress,
) -> ContractAddress {
    let declare_caretaker = declare("caretaker", FeeSettingsTrait::max_fee(MAX_FEE), Option::None)
        .expect('failed caretaker declare');

    let caretaker_calldata: Array<felt252> = array![
        admin.into(), shrine.into(), abbot.into(), sentinel.into(), equalizer.into(),
    ];
    let deploy_caretaker = deploy(
        *declare_caretaker.class_hash(),
        caretaker_calldata,
        Option::None,
        true,
        FeeSettingsTrait::max_fee(MAX_FEE),
        Option::None,
    )
        .expect('failed caretaker deploy');

    deploy_caretaker.contract_address
}

pub fn deploy_controller(admin: ContractAddress, shrine: ContractAddress) -> ContractAddress {
    let declare_controller = declare("controller", FeeSettingsTrait::max_fee(MAX_FEE), Option::None)
        .expect('failed controller declare');

    let controller_calldata: Array<felt252> = array![
        admin.into(),
        shrine.into(),
        P_GAIN.into(),
        I_GAIN.into(),
        ALPHA_P.into(),
        BETA_P.into(),
        ALPHA_I.into(),
        BETA_I.into(),
    ];
    let deploy_controller = deploy(
        *declare_controller.class_hash(),
        controller_calldata,
        Option::None,
        true,
        FeeSettingsTrait::max_fee(MAX_FEE),
        Option::None,
    )
        .expect('failed controller deploy');

    deploy_controller.contract_address
}

pub fn deploy_receptor(admin: ContractAddress, shrine: ContractAddress) -> ContractAddress {
    let declare_receptor = declare("receptor", FeeSettingsTrait::max_fee(MAX_FEE), Option::None)
        .expect('failed receptor declare');

    let num_quote_tokens: felt252 = 3;
    let receptor_calldata: Array<felt252> = array![
        admin.into(),
        shrine.into(),
        addresses::mainnet::EKUBO_ORACLE_EXTENSION.into(),
        addresses::mainnet::EKUBO_CORE.into(),
        RECEPTOR_UPDATE_FREQUENCY.into(),
        RECEPTOR_TWAP_DURATION.into(),
        num_quote_tokens,
        addresses::mainnet::DAI.into(),
        addresses::mainnet::USDC.into(),
        addresses::mainnet::USDT.into(),
    ];
    let deploy_receptor = deploy(
        *declare_receptor.class_hash(),
        receptor_calldata,
        Option::None,
        true,
        FeeSettingsTrait::max_fee(MAX_FEE),
        Option::None,
    )
        .expect('failed receptor deploy');

    deploy_receptor.contract_address
}

pub fn declare_gate() -> ClassHash {
    *declare("gate", FeeSettingsTrait::max_fee(MAX_FEE), Option::None).expect('failed gate declare').class_hash()
}

pub fn deploy_gate(
    gate_class_hash: ClassHash,
    shrine: ContractAddress,
    token: ContractAddress,
    sentinel: ContractAddress,
    token_name: ByteArray,
) -> ContractAddress {
    let gate_calldata: Array<felt252> = array![shrine.into(), token.into(), sentinel.into()];
    let deploy_gate_result = deploy(
        gate_class_hash, gate_calldata, Option::None, true, FeeSettingsTrait::max_fee(MAX_FEE), Option::None,
    );
    if deploy_gate_result.is_err() {
        panic!("failed {} gate deploy", token_name);
    }
    deploy_gate_result.unwrap().contract_address
}

// `quote_tokens` are the three stable quote tokens the oracle extension is read against
// (addresses::mainnet::{DAI, USDC, USDT} on mainnet; mock mintables on devnet). Each needs an
// EKUBO oracle pool with liquidity, which is why mainnet quotes through native USDC and not the
// bridged USDC.e: anyone can move an empty pool's tick for free.
// Note that this works only for mainnet because Sepolia only has USDC and USDT so we are
// unable to have 3 quote tokens in the first place.
pub fn deploy_ekubo(
    admin: ContractAddress,
    oracle_extension: ContractAddress,
    ekubo_core: ContractAddress,
    quote_tokens: Span<ContractAddress>,
) -> ContractAddress {
    let declare_ekubo = declare("ekubo", FeeSettingsTrait::max_fee(MAX_FEE), Option::None)
        .expect('failed ekubo declare');

    let mut calldata: Array<felt252> = array![
        admin.into(), oracle_extension.into(), ekubo_core.into(), EKUBO_TWAP_DURATION.into(),
    ];
    quote_tokens.serialize(ref calldata);

    let deploy_ekubo = deploy(
        *declare_ekubo.class_hash(), calldata, Option::None, true, FeeSettingsTrait::max_fee(MAX_FEE), Option::None,
    )
        .expect('failed ekubo deploy');

    deploy_ekubo.contract_address
}

pub fn deploy_transmuter_restricted(
    admin: ContractAddress, shrine: ContractAddress, asset: ContractAddress, receiver: ContractAddress, ceiling: u128,
) -> ContractAddress {
    let declare_transmuter_restricted = declare(
        "transmuter_restricted", FeeSettingsTrait::max_fee(MAX_FEE), Option::None,
    )
        .expect('failed transmuter(r) declare');
    let calldata: Array<felt252> = array![admin.into(), shrine.into(), asset.into(), receiver.into(), ceiling.into()];

    let deploy_transmuter_restricted = deploy(
        *declare_transmuter_restricted.class_hash(),
        calldata,
        Option::None,
        true,
        FeeSettingsTrait::max_fee(MAX_FEE),
        Option::None,
    )
        .expect('failed transmuter(r) deploy');

    deploy_transmuter_restricted.contract_address
}

pub fn deploy_independent_adapter(
    admin: ContractAddress,
    spot_oracle: ContractAddress,
    twap_oracle: ContractAddress,
    ekubo_oracle: ContractAddress,
    freshness: u64,
    sources: u32,
    epsilon: u128,
) -> ContractAddress {
    let declare_independent = declare("independent_adapter", FeeSettingsTrait::max_fee(MAX_FEE), Option::None)
        .expect('failed independent declare');
    let calldata: Array<felt252> = array![
        admin.into(),
        spot_oracle.into(),
        twap_oracle.into(),
        ekubo_oracle.into(),
        freshness.into(),
        sources.into(),
        epsilon.into(),
    ];

    let deploy_independent = deploy(
        *declare_independent.class_hash(),
        calldata,
        Option::None,
        true,
        FeeSettingsTrait::max_fee(MAX_FEE),
        Option::None,
    )
        .expect('failed independent deploy');

    deploy_independent.contract_address
}

// `core` is Ekubo Core (addresses::mainnet::EKUBO_CORE on mainnet — NOT the Opus `EKUBO`
// deployment, which is the v1 ekubo oracle contract); `oracle_token` is the extension's
// oracle token (addresses::mainnet::EKUBO_TOKEN).
pub fn deploy_native_adapter(
    admin: ContractAddress, core: ContractAddress, ekubo_oracle: ContractAddress, oracle_token: ContractAddress,
) -> ContractAddress {
    let declare_native = declare("native_adapter", FeeSettingsTrait::max_fee(MAX_FEE), Option::None)
        .expect('failed native declare');
    let calldata: Array<felt252> = array![admin.into(), core.into(), ekubo_oracle.into(), oracle_token.into()];

    let deploy_native = deploy(
        *declare_native.class_hash(), calldata, Option::None, true, FeeSettingsTrait::max_fee(MAX_FEE), Option::None,
    )
        .expect('failed native deploy');

    deploy_native.contract_address
}
