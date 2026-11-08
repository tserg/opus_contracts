use starknet::ContractAddress;
use wadray::Wad;

// Read-only reference view for the Native adapter's agreement check: a single oracle
// extension price without any pessimism applied, so the adapter can compare a specific
// pair at a specific duration (e.g. the 60s spot price against an independent reference
// pool's spot) like-for-like.
#[starknet::interface]
pub trait IEkuboReferencePool<TContractState> {
    // The converted price of `asset` in `counterpart` terms over `duration` — the counterpart
    // may be any token, not just a configured quote token. The caller supplies both tokens'
    // decimals (the Native adapter caches them per reference pool) so the view makes no token
    // calls
    fn get_pair_price(
        self: @TContractState,
        asset: ContractAddress,
        asset_decimals: u8,
        counterpart: ContractAddress,
        counterpart_decimals: u8,
        duration: u64,
    ) -> Wad;
}
