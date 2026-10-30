use core::array::ArrayTrait;
use opus::types::YangOracleClass;
use opus::types::pragma::PairSettings;
use scripts::constants::MAX_FEE;
use sncast_std::{DisplayContractAddress, FeeSettingsTrait, invoke};
use starknet::ContractAddress;
use wadray::Ray;

pub fn grant_role(target: ContractAddress, account: ContractAddress, role: u128, msg: ByteArray) {
    let _grant_role = invoke(
        target,
        selector!("grant_role"),
        array![role.into(), account.into()],
        FeeSettingsTrait::max_fee(MAX_FEE),
        Option::None,
    )
        .expect('grant role failed');

    println!("Role granted: {}", msg);
}

pub fn revoke_role(target: ContractAddress, account: ContractAddress, role: u128, msg: ByteArray) {
    let _grant_role = invoke(
        target,
        selector!("revoke_role"),
        array![role.into(), account.into()],
        FeeSettingsTrait::max_fee(MAX_FEE),
        Option::None,
    )
        .expect('revoke role failed');

    println!("Role revoked: {}", msg);
}

pub fn transfer_admin_and_role(
    target: ContractAddress, new_admin: ContractAddress, role: u128, module_name: ByteArray,
) {
    let _grant_admin_role = invoke(
        target,
        selector!("grant_role"),
        array![role.into(), new_admin.into()],
        FeeSettingsTrait::max_fee(MAX_FEE),
        Option::None,
    )
        .expect('grant role to new admin failed');

    let _renounce_admin_role = invoke(
        target, selector!("renounce_role"), array![role.into()], FeeSettingsTrait::max_fee(MAX_FEE), Option::None,
    )
        .expect('renounce role failed');

    let _transfer_admin = invoke(
        target,
        selector!("set_pending_admin"),
        array![new_admin.into()],
        FeeSettingsTrait::max_fee(MAX_FEE),
        Option::None,
    )
        .expect('set pending admin failed');

    println!("Set pending admin for: {}", module_name);
}

pub fn set_class_adapter(seer: ContractAddress, class: YangOracleClass, adapter: ContractAddress) {
    let mut calldata: Array<felt252> = Default::default();
    class.serialize(ref calldata);
    calldata.append(adapter.into());

    let _set_class_adapter = invoke(
        seer, selector!("set_class_adapter"), calldata, FeeSettingsTrait::max_fee(MAX_FEE), Option::None,
    )
        .expect('set class adapter failed');

    println!("Class adapter set");
}

pub fn set_yang_oracle_class(seer: ContractAddress, yang: ContractAddress, class: YangOracleClass, msg: ByteArray) {
    let mut calldata: Array<felt252> = array![yang.into()];
    class.serialize(ref calldata);

    let _set_yang_oracle_class = invoke(
        seer, selector!("set_yang_oracle_class"), calldata, FeeSettingsTrait::max_fee(MAX_FEE), Option::None,
    )
        .expect('set yang oracle class failed');

    println!("Yang oracle class set: {}", msg);
}

pub fn add_yang_to_sentinel(
    sentinel: ContractAddress,
    asset: ContractAddress,
    gate: ContractAddress,
    asset_name: ByteArray,
    initial_asset_amt: u128,
    initial_asset_max: u128,
    initial_threshold: u128,
    initial_price: u128,
    initial_base_rate: u128,
) {
    println!("Approving initial amount: {}", asset_name);

    let _approve_token = invoke(
        asset,
        selector!("approve"),
        array![sentinel.into(), initial_asset_amt.into(), 0],
        FeeSettingsTrait::max_fee(MAX_FEE),
        Option::None,
    )
        .expect('approve asset failed');

    let add_yang_calldata: Array<felt252> = array![
        asset.into(),
        initial_asset_max.into(),
        initial_threshold.into(),
        initial_price.into(),
        initial_base_rate.into(),
        gate.into(),
    ];
    let _add_yang = invoke(
        sentinel, selector!("add_yang"), add_yang_calldata, FeeSettingsTrait::max_fee(MAX_FEE), Option::None,
    )
        .expect('add yang failed');

    println!("Yang successfully added: {}", asset_name)
}

pub fn set_asset_config_for_oracle(
    oracle: ContractAddress, asset: ContractAddress, pair_settings: PairSettings, epsilon: Ray, stale_budget: u64,
) {
    let mut calldata = array![asset.into()];
    pair_settings.serialize(ref calldata);
    epsilon.serialize(ref calldata);
    calldata.append(stale_budget.into());
    let _set_asset_config = invoke(
        oracle, selector!("set_asset_config"), calldata, FeeSettingsTrait::max_fee(MAX_FEE), Option::None,
    )
        .expect('set asset config failed');
}
