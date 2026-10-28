use opus::types::{Directive, GuardParams, YangClass};
use starknet::ContractAddress;
use wadray::Wad;

#[starknet::interface]
pub trait IMockPriceGuard<TContractState> {
    fn get_params(self: @TContractState, class: YangClass) -> GuardParams;
    fn get_pins(self: @TContractState, yang: ContractAddress) -> (u32, u32);
    fn set_params(ref self: TContractState, class: YangClass, params: GuardParams);
    fn reset_pins(ref self: TContractState, yang: ContractAddress);
    fn bound(
        ref self: TContractState, yang: ContractAddress, candidate: Wad, directive: Directive, class: YangClass,
    ) -> Wad;
}

// Thin host exposing the price guard component against a real Shrine, so the guard
// math can be exercised in isolation from the Seer
#[starknet::contract]
pub mod mock_price_guard {
    use opus::interfaces::IShrine::IShrineDispatcher;
    use opus::types::{Directive, GuardParams, YangClass};
    use opus::utils::price_guard::price_guard_component;
    use starknet::ContractAddress;
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use wadray::Wad;
    use super::IMockPriceGuard;

    component!(path: price_guard_component, storage: price_guard, event: PriceGuardEvent);

    impl PriceGuardHelpers = price_guard_component::PriceGuardHelpers<ContractState>;

    #[storage]
    struct Storage {
        #[substorage(v0)]
        price_guard: price_guard_component::Storage,
        shrine: IShrineDispatcher,
    }

    #[event]
    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub enum Event {
        PriceGuardEvent: price_guard_component::Event,
    }

    #[constructor]
    fn constructor(
        ref self: ContractState, shrine: ContractAddress, independent_params: GuardParams, native_params: GuardParams,
    ) {
        self.shrine.write(IShrineDispatcher { contract_address: shrine });
        self.price_guard.set_params(YangClass::Independent, independent_params);
        self.price_guard.set_params(YangClass::Native, native_params);
    }

    #[abi(embed_v0)]
    impl IMockPriceGuardImpl of IMockPriceGuard<ContractState> {
        fn get_params(self: @ContractState, class: YangClass) -> GuardParams {
            self.price_guard.get_params(class)
        }

        fn get_pins(self: @ContractState, yang: ContractAddress) -> (u32, u32) {
            self.price_guard.get_pins(yang)
        }

        fn set_params(ref self: ContractState, class: YangClass, params: GuardParams) {
            self.price_guard.set_params(class, params);
        }

        fn reset_pins(ref self: ContractState, yang: ContractAddress) {
            self.price_guard.reset_pins(yang);
        }

        fn bound(
            ref self: ContractState, yang: ContractAddress, candidate: Wad, directive: Directive, class: YangClass,
        ) -> Wad {
            self.price_guard.bound(yang, candidate, directive, class, self.shrine.read())
        }
    }
}
