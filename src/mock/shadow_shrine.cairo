use opus::types::YangSuspensionStatus;
use starknet::ContractAddress;
use wadray::Wad;

// The entry points of the Shrine that the Seer and its price guard call, under the Shrine's own names and
// signatures, so that a Seer constructed with this contract's address calls them through `IShrineDispatcher`
#[starknet::interface]
pub trait IShadowShrine<TContractState> {
    fn get_shrine(self: @TContractState) -> ContractAddress;
    fn get_current_yang_price(self: @TContractState, yang: ContractAddress) -> (Wad, Wad, u64);
    fn get_yang_price(self: @TContractState, yang: ContractAddress, interval: u64) -> (Wad, Wad);
    fn get_yang_suspension_status(self: @TContractState, yang: ContractAddress) -> YangSuspensionStatus;
    fn advance(ref self: TContractState, yang: ContractAddress, price: Wad);
}

// Stands in for the Shrine behind a Seer that is run beside the live one, to see what it would store: the reads
// are the real Shrine's, and `advance` reports the price in an event instead of storing it. It holds no role on
// the Shrine and writes nothing to it.
//
// The price history the guard bounds from is therefore the real Shrine's, written by the live Seer: each shadow
// update is bounded from the live stack's last price, not from the shadow's own earlier results, and a second
// shadow update in an interval is not held by the guard unless the live Seer has stored a price in it.
#[starknet::contract]
pub mod shadow_shrine {
    use core::num::traits::Zero;
    use opus::core::shrine::shrine::TIME_INTERVAL;
    use opus::interfaces::IShrine::{IShrineDispatcher, IShrineDispatcherTrait};
    use opus::types::YangSuspensionStatus;
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use starknet::{ContractAddress, get_block_timestamp, get_caller_address};
    use wadray::Wad;
    use super::IShadowShrine;

    #[storage]
    struct Storage {
        // The Shrine whose reads this contract answers with
        shrine: IShrineDispatcher,
    }

    #[event]
    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub enum Event {
        ShadowYangPriceUpdated: ShadowYangPriceUpdated,
    }

    // The price a caller would have stored for `yang` in `interval`, beside the Shrine's price for the yang at
    // that moment and the interval it was stored in. Anyone can call `advance`, so the caller is keyed: monitoring
    // reads the events of the shadow Seer alone
    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct ShadowYangPriceUpdated {
        #[key]
        pub caller: ContractAddress,
        #[key]
        pub yang: ContractAddress,
        pub price: Wad,
        pub interval: u64,
        pub shrine_price: Wad,
        pub shrine_interval: u64,
    }

    #[constructor]
    fn constructor(ref self: ContractState, shrine: ContractAddress) {
        assert(shrine.is_non_zero(), 'SSH: Zero address');

        self.shrine.write(IShrineDispatcher { contract_address: shrine });
    }

    #[abi(embed_v0)]
    impl IShadowShrineImpl of IShadowShrine<ContractState> {
        fn get_shrine(self: @ContractState) -> ContractAddress {
            self.shrine.read().contract_address
        }

        fn get_current_yang_price(self: @ContractState, yang: ContractAddress) -> (Wad, Wad, u64) {
            self.shrine.read().get_current_yang_price(yang)
        }

        fn get_yang_price(self: @ContractState, yang: ContractAddress, interval: u64) -> (Wad, Wad) {
            self.shrine.read().get_yang_price(yang, interval)
        }

        fn get_yang_suspension_status(self: @ContractState, yang: ContractAddress) -> YangSuspensionStatus {
            self.shrine.read().get_yang_suspension_status(yang)
        }

        fn advance(ref self: ContractState, yang: ContractAddress, price: Wad) {
            let (shrine_price, _, shrine_interval): (Wad, Wad, u64) = self.shrine.read().get_current_yang_price(yang);

            self
                .emit(
                    ShadowYangPriceUpdated {
                        caller: get_caller_address(),
                        yang,
                        price,
                        interval: get_block_timestamp() / TIME_INTERVAL,
                        shrine_price,
                        shrine_interval,
                    },
                );
        }
    }
}
