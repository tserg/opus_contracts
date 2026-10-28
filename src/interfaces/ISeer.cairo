use opus::types::{GuardParams, PriceType, YangClass};
use starknet::ContractAddress;

#[starknet::interface]
pub trait ISeer<TContractState> {
    fn get_class_adapter(self: @TContractState, class: YangClass) -> ContractAddress;
    fn get_yang_class(self: @TContractState, yang: ContractAddress) -> YangClass;
    fn get_update_frequency(self: @TContractState) -> u64;
    fn get_yang_price_type(self: @TContractState, yang: ContractAddress) -> PriceType;
    fn get_guard_params(self: @TContractState, class: YangClass) -> GuardParams;
    fn get_pins(self: @TContractState, yang: ContractAddress) -> (u32, u32);
    fn set_class_adapter(ref self: TContractState, class: YangClass, adapter: ContractAddress);
    fn set_yang_class(ref self: TContractState, yang: ContractAddress, class: YangClass);
    fn set_guard_params(ref self: TContractState, class: YangClass, params: GuardParams);
    fn set_update_frequency(ref self: TContractState, new_frequency: u64);
    fn set_yang_price_type(ref self: TContractState, yang: ContractAddress, price_type: PriceType);
    fn update_prices(ref self: TContractState);
}
