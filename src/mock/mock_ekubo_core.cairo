use opus::types::ekubo::PoolKey;

#[starknet::interface]
pub trait IMockEkuboCore<TContractState> {
    fn set_pool_liquidity(ref self: TContractState, pool_key: PoolKey, liquidity: u128);
    fn set_pool_price(ref self: TContractState, pool_key: PoolKey, sqrt_ratio: u256);
}

#[starknet::contract]
pub mod mock_ekubo_core {
    use opus::external::interfaces::IEkuboCore;
    use opus::types::ekubo::{I129, PoolKey, PoolPrice};
    use starknet::ContractAddress;
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};
    use super::IMockEkuboCore;

    #[storage]
    struct Storage {
        // Mapping from (token0, token1, extension) to pool liquidity
        liquidity: Map<(ContractAddress, ContractAddress, ContractAddress), u128>,
        // Mapping from (token0, token1, extension) to pool sqrt ratio
        sqrt_ratio: Map<(ContractAddress, ContractAddress, ContractAddress), u256>,
    }

    #[abi(embed_v0)]
    impl IMockEkuboCoreImpl of IMockEkuboCore<ContractState> {
        fn set_pool_liquidity(ref self: ContractState, pool_key: PoolKey, liquidity: u128) {
            self.liquidity.write((pool_key.token0, pool_key.token1, pool_key.extension), liquidity);
        }

        fn set_pool_price(ref self: ContractState, pool_key: PoolKey, sqrt_ratio: u256) {
            self.sqrt_ratio.write((pool_key.token0, pool_key.token1, pool_key.extension), sqrt_ratio);
        }
    }

    #[abi(embed_v0)]
    impl IEkuboCoreImpl of IEkuboCore<ContractState> {
        fn get_pool_liquidity(self: @ContractState, pool_key: PoolKey) -> u128 {
            self.liquidity.read((pool_key.token0, pool_key.token1, pool_key.extension))
        }

        fn get_pool_price(self: @ContractState, pool_key: PoolKey) -> PoolPrice {
            PoolPrice {
                sqrt_ratio: self.sqrt_ratio.read((pool_key.token0, pool_key.token1, pool_key.extension)),
                tick: I129 { mag: 0, sign: false },
            }
        }
    }
}
