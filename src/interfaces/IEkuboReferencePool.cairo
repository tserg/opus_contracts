use starknet::ContractAddress;
use wadray::Wad;

// Read-only reference views for the class adapters' agreement checks: individual oracle
// extension quotes without any pessimism applied, so an adapter can compare a specific
// pair at a specific duration (e.g. the 60s spot leg against an independent reference
// pool's spot) like-for-like. Pricing itself goes through `IOracle::fetch_price`
// (pessimistic min of the spot and long quote medians).
#[starknet::interface]
pub trait IEkuboReferencePool<TContractState> {
    // A single converted quote of `asset` in `quote_token` over `duration`;
    // zero when the extension has no data for the pair.
    fn get_leg(self: @TContractState, asset: ContractAddress, quote_token: ContractAddress, duration: u64) -> Wad;
    // The quotes of `asset` in all configured quote tokens over `duration`; zeros allowed.
    fn get_legs(self: @TContractState, asset: ContractAddress, duration: u64) -> Span<Wad>;
}
