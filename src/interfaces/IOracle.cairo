use starknet::ContractAddress;
use wadray::Wad;

#[starknet::interface]
pub trait IOracle<TContractState> {
    // human readable identifier
    fn get_name(self: @TContractState) -> felt252;

    fn get_oracles(self: @TContractState) -> Span<ContractAddress>;

    // Prices each of `assets` in one call: the result at index i belongs to `assets[i]`, and
    // each succeeds or fails on its own
    //
    // has to be ref self to allow emitting events from the function
    fn fetch_prices(ref self: TContractState, assets: Span<ContractAddress>) -> Span<Result<Wad, felt252>>;
}
