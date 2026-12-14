use opus::types::YangAdapterClass;
use starknet::ContractAddress;

#[starknet::interface]
pub trait ISeer<TContractState> {
    fn get_class_adapter(self: @TContractState, class: YangAdapterClass) -> ContractAddress;
    fn get_yang_adapter_class(self: @TContractState, yang: ContractAddress) -> YangAdapterClass;
    fn set_class_adapter(ref self: TContractState, class: YangAdapterClass, adapter: ContractAddress);
    fn set_yang_adapter_class(ref self: TContractState, yang: ContractAddress, class: YangAdapterClass);
    fn update_prices(ref self: TContractState);
    fn update_yang_prices(ref self: TContractState, yangs: Span<ContractAddress>);
}
