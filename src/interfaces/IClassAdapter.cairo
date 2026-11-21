use opus::types::BoundDirective;
use starknet::ContractAddress;
use wadray::Wad;

#[starknet::interface]
pub trait IClassAdapter<TContractState> {
    // human readable identifier
    fn get_name(self: @TContractState) -> felt252;

    // Prices each of `assets` in one call: the result at index i belongs to `assets[i]`, and each
    // succeeds or fails on its own, so one broken feed never blocks the others.
    //
    // The directive (Exempt/Standard/DownAccelerated/UpFrozen) is computed inside the adapter and
    // steers the price guard.
    //
    // has to be ref self to allow emitting events from the function
    fn fetch(ref self: TContractState, assets: Span<ContractAddress>) -> Span<Result<(Wad, BoundDirective), felt252>>;
}
