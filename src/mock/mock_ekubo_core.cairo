use opus::types::ekubo::PoolKey;

#[starknet::interface]
pub trait IMockEkuboCore<TContractState> {
    fn set_pool_liquidity(ref self: TContractState, pool_key: PoolKey, liquidity: u128);
    fn set_pool_price(ref self: TContractState, pool_key: PoolKey, sqrt_ratio: u256);
}

#[starknet::contract]
pub mod mock_ekubo_core {
    use opus::external::interfaces::IEkuboCore;
    use opus::types::ekubo::{PoolKey, PoolPrice, i129};
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};
    use super::IMockEkuboCore;

    #[storage]
    struct Storage {
        // Keyed by the full PoolKey, mirroring Ekubo Core: pools differing only in fee or
        // tick spacing are distinct pools
        liquidity: Map<PoolKey, u128>,
        sqrt_ratio: Map<PoolKey, u256>,
    }

    #[abi(embed_v0)]
    impl IMockEkuboCoreImpl of IMockEkuboCore<ContractState> {
        fn set_pool_liquidity(ref self: ContractState, pool_key: PoolKey, liquidity: u128) {
            self.liquidity.write(pool_key, liquidity);
        }

        fn set_pool_price(ref self: ContractState, pool_key: PoolKey, sqrt_ratio: u256) {
            self.sqrt_ratio.write(pool_key, sqrt_ratio);
        }
    }

    #[abi(embed_v0)]
    impl IEkuboCoreImpl of IEkuboCore<ContractState> {
        fn get_pool_liquidity(self: @ContractState, pool_key: PoolKey) -> u128 {
            self.liquidity.read(pool_key)
        }

        fn get_pool_price(self: @ContractState, pool_key: PoolKey) -> PoolPrice {
            PoolPrice { sqrt_ratio: self.sqrt_ratio.read(pool_key), tick: i129 { mag: 0, sign: false } }
        }
    }
}
