use starknet::ContractAddress;

#[starknet::interface]
pub trait IMockEkuboOracleExtension<TContractState> {
    // Timestamps are ignored
    fn next_get_price_x128_over_last(
        ref self: TContractState, base_token: ContractAddress, quote_token: ContractAddress, price: u256,
    );
    // Period-aware overlay: once set, takes precedence over the period-less price, zero included
    fn next_get_price_x128_over_last_for_period(
        ref self: TContractState, base_token: ContractAddress, quote_token: ContractAddress, period: u64, price: u256,
    );
    // The read of the pair over `period` reverts, as the extension does for a pool held at an
    // extreme tick for the whole window
    fn next_get_price_x128_over_last_reverts(
        ref self: TContractState, base_token: ContractAddress, quote_token: ContractAddress, period: u64,
    );
}

#[starknet::contract]
pub mod mock_ekubo_oracle_extension {
    use opus::external::interfaces::IEkuboOracleExtension;
    use starknet::ContractAddress;
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess, StoragePointerWriteAccess,
    };
    use super::IMockEkuboOracleExtension;

    #[storage]
    struct Storage {
        // The token every extension pool pairs with, which the oracle adapter composes quotes through
        oracle_token: ContractAddress,
        // Mapping from (base token, quote token) to x128 price
        price: Map<(ContractAddress, ContractAddress), u256>,
        // Mapping from (base token, quote token, period) to x128 price, and whether it is set;
        // a set entry takes precedence over `price`
        period_price: Map<(ContractAddress, ContractAddress, u64), u256>,
        period_price_set: Map<(ContractAddress, ContractAddress, u64), bool>,
        // Whether the read of the pair over `period` reverts, ahead of both price maps
        reverts: Map<(ContractAddress, ContractAddress, u64), bool>,
    }

    #[constructor]
    fn constructor(ref self: ContractState, oracle_token: ContractAddress) {
        self.oracle_token.write(oracle_token);
    }

    #[abi(embed_v0)]
    impl IMockEkuboOracleExtensionImpl of IMockEkuboOracleExtension<ContractState> {
        fn next_get_price_x128_over_last(
            ref self: ContractState, base_token: ContractAddress, quote_token: ContractAddress, price: u256,
        ) {
            self.price.write((base_token, quote_token), price);
        }

        fn next_get_price_x128_over_last_for_period(
            ref self: ContractState,
            base_token: ContractAddress,
            quote_token: ContractAddress,
            period: u64,
            price: u256,
        ) {
            self.period_price.write((base_token, quote_token, period), price);
            self.period_price_set.write((base_token, quote_token, period), true);
        }

        fn next_get_price_x128_over_last_reverts(
            ref self: ContractState, base_token: ContractAddress, quote_token: ContractAddress, period: u64,
        ) {
            self.reverts.write((base_token, quote_token, period), true);
        }
    }

    #[abi(embed_v0)]
    impl IEkuboOracleExtensionImpl of IEkuboOracleExtension<ContractState> {
        fn get_price_x128_over_last(
            self: @ContractState, base_token: ContractAddress, quote_token: ContractAddress, period: u64,
        ) -> u256 {
            assert(!self.reverts.read((base_token, quote_token, period)), 'TICK_MAGNITUDE');
            if self.period_price_set.read((base_token, quote_token, period)) {
                return self.period_price.read((base_token, quote_token, period));
            }
            self.price.read((base_token, quote_token))
        }

        fn get_oracle_token(self: @ContractState) -> ContractAddress {
            self.oracle_token.read()
        }
    }
}
