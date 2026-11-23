use opus::types::ekubo::{PoolKey, PoolPrice};
use opus::types::pragma;
use starknet::ContractAddress;

#[starknet::interface]
pub trait IEkuboOracleExtension<TContractState> {
    // Returns the geomean average price of a token as a 128.128 between the given start and end
    // time
    fn get_price_x128_over_last(
        self: @TContractState, base_token: ContractAddress, quote_token: ContractAddress, period: u64,
    ) -> u256;
    // Returns the set oracle token
    fn get_oracle_token(self: @TContractState) -> ContractAddress;
}

#[starknet::interface]
pub trait IEkuboCore<TContractState> {
    fn get_pool_liquidity(self: @TContractState, pool_key: PoolKey) -> u128;
    fn get_pool_price(self: @TContractState, pool_key: PoolKey) -> PoolPrice;
}

#[starknet::interface]
pub trait IPragmaSpotOracle<TContractState> {
    fn get_data(
        self: @TContractState, data_type: pragma::DataType, aggregation_mode: pragma::AggregationMode,
    ) -> pragma::PragmaPricesResponse;
    // Each data type's median, in input order, over the given sources or, with none given, over the
    // pair's own sources as `get_data` aggregates them. Unlike `get_data`, it does not route a pair
    // Pragma prices by conversion, which it reads as an all-zero response
    fn get_data_median_multi(
        self: @TContractState, data_types: Span<pragma::DataType>, sources: Span<felt252>,
    ) -> Span<pragma::PragmaPricesResponse>;
    // The index of the pair's latest checkpoint, and whether it has any
    fn get_latest_checkpoint_index(
        self: @TContractState, data_type: pragma::DataType, aggregation_mode: pragma::AggregationMode,
    ) -> (u64, bool);
    // The pair's last checkpoint at or before `timestamp`, and its index
    fn get_last_checkpoint_before(
        self: @TContractState, data_type: pragma::DataType, timestamp: u64, aggregation_mode: pragma::AggregationMode,
    ) -> (pragma::Checkpoint, u64);
    fn get_checkpoint(
        self: @TContractState,
        data_type: pragma::DataType,
        checkpoint_index: u64,
        aggregation_mode: pragma::AggregationMode,
    ) -> pragma::Checkpoint;
}

#[starknet::interface]
pub trait IPragmaTwapOracle<TContractState> {
    fn calculate_twap(
        self: @TContractState,
        data_type: pragma::DataType,
        aggregation_mode: pragma::AggregationMode,
        time: u64,
        start_time: u64,
    ) -> (u128, u32);
}

#[starknet::interface]
pub trait ITask<TContractState> {
    fn probe_task(self: @TContractState) -> bool;
    fn execute_task(ref self: TContractState);
}
