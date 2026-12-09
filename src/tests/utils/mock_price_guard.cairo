use opus::types::{BoundDirective, YangAdapterClass};
use starknet::ContractAddress;
use wadray::Wad;

// Test-only entrypoints; the guard's own surface is embedded as `IPriceGuard`, as in the Seer
#[starknet::interface]
pub trait IMockPriceGuard<TContractState> {
    fn reset_consecutive_clamps(ref self: TContractState, yang: ContractAddress);
    // A candidate whose TWAP sits at the candidate itself
    fn bound(
        ref self: TContractState,
        yang: ContractAddress,
        candidate: Wad,
        directive: BoundDirective,
        class: YangAdapterClass,
    ) -> Wad;
    fn bound_with_twap(
        ref self: TContractState,
        yang: ContractAddress,
        candidate: Wad,
        twap_candidate: Wad,
        directive: BoundDirective,
        class: YangAdapterClass,
    ) -> Wad;
}

// Thin host exposing the price guard component against a real Shrine, so the guard
// math can be exercised in isolation from the Seer
#[starknet::contract]
pub mod mock_price_guard {
    use opus::interfaces::IShrine::IShrineDispatcher;
    use opus::types::{BoundDirective, ConsecutiveClamps, GuardParams, YangAdapterClass};
    use opus::utils::price_guard::{IPriceGuard, price_guard_component};
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use starknet::{ContractAddress, get_block_timestamp};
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
        self.price_guard.set_params(YangAdapterClass::Independent, independent_params);
        self.price_guard.set_params(YangAdapterClass::Native, native_params);
    }

    #[abi(embed_v0)]
    impl IPriceGuardImpl of IPriceGuard<ContractState> {
        fn get_guard_params(self: @ContractState, class: YangAdapterClass) -> GuardParams {
            self.price_guard.get_params(class)
        }

        fn get_consecutive_clamps(self: @ContractState, yang: ContractAddress) -> ConsecutiveClamps {
            self.price_guard.get_consecutive_clamps(yang)
        }

        fn set_guard_params(ref self: ContractState, class: YangAdapterClass, params: GuardParams) {
            self.price_guard.set_params(class, params);
        }
    }

    #[abi(embed_v0)]
    impl IMockPriceGuardImpl of IMockPriceGuard<ContractState> {
        fn reset_consecutive_clamps(ref self: ContractState, yang: ContractAddress) {
            self.price_guard.reset_consecutive_clamps(yang);
        }

        fn bound(
            ref self: ContractState,
            yang: ContractAddress,
            candidate: Wad,
            directive: BoundDirective,
            class: YangAdapterClass,
        ) -> Wad {
            self.bound_with_twap(yang, candidate, candidate, directive, class)
        }

        fn bound_with_twap(
            ref self: ContractState,
            yang: ContractAddress,
            candidate: Wad,
            twap_candidate: Wad,
            directive: BoundDirective,
            class: YangAdapterClass,
        ) -> Wad {
            self
                .price_guard
                .bound(self.shrine.read(), yang, candidate, twap_candidate, directive, class, get_block_timestamp())
        }
    }
}
