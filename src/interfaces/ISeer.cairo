use opus::types::{GuardParams, PriceType, YangOracleClass};
use starknet::ContractAddress;

#[starknet::interface]
pub trait ISeer<TContractState> {
    fn get_class_adapter(self: @TContractState, class: YangOracleClass) -> ContractAddress;
    fn get_yang_oracle_class(self: @TContractState, yang: ContractAddress) -> YangOracleClass;
    fn get_update_frequency(self: @TContractState) -> u64;
    fn get_yang_price_type(self: @TContractState, yang: ContractAddress) -> PriceType;
    fn get_guard_params(self: @TContractState, class: YangOracleClass) -> GuardParams;
    fn get_consecutive_clamps(self: @TContractState, yang: ContractAddress) -> (u32, u32);
    fn set_class_adapter(ref self: TContractState, class: YangOracleClass, adapter: ContractAddress);
    fn set_yang_oracle_class(ref self: TContractState, yang: ContractAddress, class: YangOracleClass);
    fn set_guard_params(ref self: TContractState, class: YangOracleClass, params: GuardParams);
    fn set_update_frequency(ref self: TContractState, new_frequency: u64);
    fn set_yang_price_type(ref self: TContractState, yang: ContractAddress, price_type: PriceType);
    fn update_prices(ref self: TContractState);
}
