use opus::types::pragma::PragmaPricesResponse;

// A modified version of `PragmaPricesResponse` struct that drops `expiration_timestamp`,
// which is an `Option`. Otherwise, trying to write `expiration_timestamp` to storage
// when its value is `Option::None` causes the value of `price` to be zero.
#[derive(Copy, Drop, Serde, starknet::Store)]
struct PragmaPricesResponseWrapper {
    price: u128,
    decimals: u32,
    last_updated_timestamp: u64,
    num_sources_aggregated: u32,
}

#[starknet::interface]
pub trait IMockPragma<TContractState> {
    // Note that `get_data()` is part of `IPragmaSpotOracleDispatcher`
    fn next_get_data(ref self: TContractState, pair_id: felt252, response: PragmaPricesResponse);
    // Sets a valid price response based on price and number of sources
    fn next_get_valid_data(ref self: TContractState, pair_id: felt252, price: u128, num_sources: u32);
    // Makes `get_data` revert for the pair, as Pragma's does in the conversion-rate mode when the price it derives
    // from the vault's rate is zero ('Price conversion failed') or the vault's call reverts; the batched median
    // read still answers
    fn set_get_data_reverts(ref self: TContractState, pair_id: felt252, reverts: bool);
    // Note that `calculate_twap()` is part of `IPragmaTwapOracleDispatcher`
    fn next_calculate_twap(ref self: TContractState, pair_id: felt252, response: (u128, u32));
    // Appends a checkpoint at `timestamp`, later than the pair's last. From the first, the pair's checkpoint
    // reads answer as Pragma's: `get_checkpoint` reverts for a missing checkpoint and `calculate_twap` for a
    // window without a checkpoint after its first. The mock's TWAP stays the one set by `next_calculate_twap`
    fn next_checkpoint(ref self: TContractState, pair_id: felt252, timestamp: u64);
}

#[starknet::contract]
pub mod mock_pragma {
    use core::num::traits::Zero;
    use opus::constants::PRAGMA_DECIMALS;
    use opus::external::interfaces::{IPragmaSpotOracle, IPragmaTwapOracle};
    use opus::types::pragma::{AggregationMode, Checkpoint, DataType, PragmaPricesResponse};
    use starknet::get_block_timestamp;
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};
    use super::{IMockPragma, PragmaPricesResponseWrapper};

    #[storage]
    struct Storage {
        // Mapping from pair ID to price response data struct for get_data
        get_data_response: Map<felt252, PragmaPricesResponseWrapper>,
        // Mapping from pair ID to TWAP response for calculate_twap
        calculate_twap_response: Map<felt252, (u128, u32)>,
        // Number of checkpoints per pair ID, for every aggregation mode
        checkpoint_counts: Map<felt252, u64>,
        // (pair ID, checkpoint index) -> checkpoint timestamp
        checkpoint_timestamps: Map<(felt252, u64), u64>,
        // Pair IDs whose `get_data` reverts
        get_data_reverts: Map<felt252, bool>,
    }

    #[abi(embed_v0)]
    impl IMockPragmaImpl of IMockPragma<ContractState> {
        fn next_get_data(ref self: ContractState, pair_id: felt252, response: PragmaPricesResponse) {
            self
                .get_data_response
                .write(
                    pair_id,
                    PragmaPricesResponseWrapper {
                        price: response.price,
                        decimals: response.decimals,
                        last_updated_timestamp: response.last_updated_timestamp,
                        num_sources_aggregated: response.num_sources_aggregated,
                    },
                );
        }

        fn next_get_valid_data(ref self: ContractState, pair_id: felt252, price: u128, num_sources: u32) {
            self
                .get_data_response
                .write(
                    pair_id,
                    PragmaPricesResponseWrapper {
                        price: price,
                        decimals: PRAGMA_DECIMALS.into(),
                        last_updated_timestamp: get_block_timestamp(),
                        num_sources_aggregated: num_sources,
                    },
                );
        }

        fn set_get_data_reverts(ref self: ContractState, pair_id: felt252, reverts: bool) {
            self.get_data_reverts.write(pair_id, reverts);
        }

        fn next_calculate_twap(ref self: ContractState, pair_id: felt252, response: (u128, u32)) {
            self.calculate_twap_response.write(pair_id, response);
        }

        fn next_checkpoint(ref self: ContractState, pair_id: felt252, timestamp: u64) {
            let count: u64 = self.checkpoint_counts.read(pair_id);
            self.checkpoint_timestamps.write((pair_id, count), timestamp);
            self.checkpoint_counts.write(pair_id, count + 1);
        }
    }

    #[abi(embed_v0)]
    impl IPragmaSpotOracleImpl of IPragmaSpotOracle<ContractState> {
        fn get_data(
            self: @ContractState, data_type: DataType, aggregation_mode: AggregationMode,
        ) -> PragmaPricesResponse {
            match data_type {
                DataType::SpotEntry(pair_id) => {
                    assert(!self.get_data_reverts.read(pair_id), 'Price conversion failed');
                    spot_response(self, pair_id)
                },
                _ => { core::panic_with_felt252('only spot') },
            }
        }

        fn get_data_median_multi(
            self: @ContractState, data_types: Span<DataType>, sources: Span<felt252>,
        ) -> Span<PragmaPricesResponse> {
            let mut responses: Array<PragmaPricesResponse> = Default::default();
            for data_type in data_types {
                responses.append(spot_response(self, spot_pair_id(*data_type)));
            }
            responses.span()
        }

        // A pair without checkpoints answers as a window whose first checkpoint, index 0, always has index 1
        // after it, every timestamp reading zero: its reading expires at once, and the adapter reads the TWAP
        // set by `next_calculate_twap` at every fetch
        fn get_latest_checkpoint_index(
            self: @ContractState, data_type: DataType, aggregation_mode: AggregationMode,
        ) -> (u64, bool) {
            let count: u64 = self.checkpoint_counts.read(spot_pair_id(data_type));
            if count == 0 {
                (1, true)
            } else {
                (count - 1, true)
            }
        }

        fn get_last_checkpoint_before(
            self: @ContractState, data_type: DataType, timestamp: u64, aggregation_mode: AggregationMode,
        ) -> (Checkpoint, u64) {
            let pair_id: felt252 = spot_pair_id(data_type);
            let index: u64 = last_checkpoint_index_before(self, pair_id, timestamp);

            (checkpoint_at(self, pair_id, index, aggregation_mode), index)
        }

        fn get_checkpoint(
            self: @ContractState, data_type: DataType, checkpoint_index: u64, aggregation_mode: AggregationMode,
        ) -> Checkpoint {
            let pair_id: felt252 = spot_pair_id(data_type);
            let count: u64 = self.checkpoint_counts.read(pair_id);
            assert(count == 0 || checkpoint_index < count, 'Checkpoint does not exist');

            checkpoint_at(self, pair_id, checkpoint_index, aggregation_mode)
        }
    }

    #[abi(embed_v0)]
    impl IPragmaTwapOracleImpl of IPragmaTwapOracle<ContractState> {
        // Pragma's TWAP runs from the last checkpoint at or before `start_time` to the last at or before the
        // window's end, and needs them to differ
        fn calculate_twap(
            self: @ContractState, data_type: DataType, aggregation_mode: AggregationMode, time: u64, start_time: u64,
        ) -> (u128, u32) {
            let pair_id: felt252 = spot_pair_id(data_type);
            if self.checkpoint_counts.read(pair_id).is_non_zero() {
                let start_index: u64 = last_checkpoint_index_before(self, pair_id, start_time);
                let end_index: u64 = last_checkpoint_index_before(self, pair_id, start_time + time);
                assert(start_index != end_index, 'Not enough data');
            }

            self.calculate_twap_response.read(pair_id)
        }
    }

    fn spot_response(self: @ContractState, pair_id: felt252) -> PragmaPricesResponse {
        let wrapper: PragmaPricesResponseWrapper = self.get_data_response.read(pair_id);

        PragmaPricesResponse {
            price: wrapper.price,
            decimals: wrapper.decimals,
            last_updated_timestamp: wrapper.last_updated_timestamp,
            num_sources_aggregated: wrapper.num_sources_aggregated,
            expiration_timestamp: Option::None,
        }
    }

    fn spot_pair_id(data_type: DataType) -> felt252 {
        match data_type {
            DataType::SpotEntry(pair_id) => pair_id,
            _ => core::panic_with_felt252('only spot'),
        }
    }

    // As Pragma's search: the last checkpoint at or before `timestamp`, or the first if none is
    fn last_checkpoint_index_before(self: @ContractState, pair_id: felt252, timestamp: u64) -> u64 {
        let mut index: u64 = self.checkpoint_counts.read(pair_id);
        while index != 0 {
            index -= 1;
            if self.checkpoint_timestamps.read((pair_id, index)) <= timestamp {
                break;
            }
        }

        index
    }

    fn checkpoint_at(
        self: @ContractState, pair_id: felt252, index: u64, aggregation_mode: AggregationMode,
    ) -> Checkpoint {
        Checkpoint {
            timestamp: self.checkpoint_timestamps.read((pair_id, index)),
            value: 0,
            aggregation_mode,
            num_sources_aggregated: 0,
        }
    }
}
