use opus::types::TokenPair;
use wadray::Wad;

// Read-only reference view for the Native adapter's agreement check: oracle extension prices
// without any pessimism applied, so the adapter can compare a specific pair at a specific
// duration (e.g. the 60s spot price against an independent reference pool's spot)
// like-for-like.
#[starknet::interface]
pub trait IEkuboReferencePool<TContractState> {
    // The converted price of each pair's `asset` in its `counterpart`'s terms over `duration`, in
    // input order — the counterpart may be any token, not just a configured quote token. The
    // caller supplies both tokens' decimals (the Native adapter caches them per reference pool),
    // so the view makes no token calls
    fn get_pair_prices(self: @TContractState, pairs: Span<TokenPair>, duration: u64) -> Span<Wad>;
}
