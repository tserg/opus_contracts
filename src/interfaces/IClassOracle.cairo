use opus::types::BoundDirective;
use starknet::ContractAddress;
use wadray::Wad;

#[starknet::interface]
pub trait IClassOracle<TContractState> {
    // human readable identifier
    fn get_name(self: @TContractState) -> felt252;

    // `asset` is the price-bearing token (the yang itself, or the ERC4626 underlying for
    // Vault yangs).
    //
    // NOT the existing IOracle: the directive (Exempt/Standard/DownAccelerated/UpFrozen)
    // is computed inside the adapter and steers the price guard; a bare Wad cannot carry it, and
    // a second "get_directive" call would be non-atomic. IOracle is reused one level down, at the
    // pessimistic `ekubo` oracle boundary, where a plain price is exactly the contract.
    //
    // has to be ref self to allow emitting events from the function
    fn fetch(ref self: TContractState, asset: ContractAddress) -> Result<(Wad, BoundDirective), felt252>;
}
