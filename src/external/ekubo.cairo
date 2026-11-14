#[starknet::interface]
pub trait IEkuboOracle<TContractState> {
    // Clears the oracle token's prices cached by an update's class batches; the Seer calls it once its batches are
    // done
    fn clear_cached_oracle_token_prices(ref self: TContractState);
}

#[starknet::contract]
pub mod ekubo {
    use access_control::access_control_component;
    use core::cmp::min;
    use core::num::traits::Zero;
    use opus::external::interfaces::{IEkuboOracleExtensionDispatcher, IEkuboOracleExtensionDispatcherTrait};
    use opus::external::roles::ekubo_roles;
    use opus::interfaces::IEkuboReferencePool::IEkuboReferencePool;
    use opus::interfaces::IOracle::IOracle;
    use opus::types::{AssetInfo, QuoteTokenInfo, TokenPair};
    use opus::utils::ekubo_oracle_adapter::{IEkuboOracleAdapter, ekubo_oracle_adapter_component};
    use opus::utils::math::{convert_ekubo_oracle_price_to_wad, median_of_three};
    use starknet::ContractAddress;
    use wadray::Wad;
    use super::IEkuboOracle;

    //
    // Constants
    //

    // The duration in seconds treated as the "spot" side of the pessimistic quote;
    // the long side is the stored `twap_duration`
    pub const SPOT_TWAP_DURATION: u64 = 60;

    //
    // Components
    //

    component!(path: access_control_component, storage: access_control, event: AccessControlEvent);

    #[abi(embed_v0)]
    impl AccessControlPublic = access_control_component::AccessControl<ContractState>;
    impl AccessControlHelpers = access_control_component::AccessControlHelpers<ContractState>;

    component!(path: ekubo_oracle_adapter_component, storage: ekubo_oracle_adapter, event: EkuboOracleAdapterEvent);

    impl EkuboOracleAdapterHelpers = ekubo_oracle_adapter_component::EkuboOracleAdapterHelpers<ContractState>;

    //
    // Storage
    //

    #[storage]
    struct Storage {
        // components
        #[substorage(v0)]
        access_control: access_control_component::Storage,
        #[substorage(v0)]
        ekubo_oracle_adapter: ekubo_oracle_adapter_component::Storage,
    }

    //
    // Events
    //

    #[event]
    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub enum Event {
        AccessControlEvent: access_control_component::Event,
        EkuboOracleAdapterEvent: ekubo_oracle_adapter_component::Event,
        InvalidPriceUpdate: InvalidPriceUpdate,
    }

    // Not authoritative for monitoring: `fetch_prices` is permissionless and prices with the
    // caller-supplied decimals, so a third party can produce this event for any address (bogus
    // decimals floor healthy quotes to zero). The Seer's `PriceUpdateMissed`, emitted from the
    // adapters' configuration-cached decimals, is the authoritative unpriced-yang signal
    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct InvalidPriceUpdate {
        #[key]
        pub yang: ContractAddress,
        pub spot_quotes: Span<Wad>,
        pub long_quotes: Span<Wad>,
    }

    //
    // Constructor
    //

    #[constructor]
    fn constructor(
        ref self: ContractState,
        admin: ContractAddress,
        oracle_extension: ContractAddress,
        twap_duration: u64,
        quote_tokens: Span<ContractAddress>,
    ) {
        self.access_control.initializer(admin, Option::Some(ekubo_roles::ADMIN));

        self.ekubo_oracle_adapter.set_oracle_extension(oracle_extension);
        self.ekubo_oracle_adapter.set_twap_duration(twap_duration);
        self.ekubo_oracle_adapter.set_quote_tokens(quote_tokens);
    }

    //
    // External Ekubo oracle adapter functions
    //

    #[abi(embed_v0)]
    impl IEkuboOracleAdapterImpl of IEkuboOracleAdapter<ContractState> {
        fn get_oracle_extension(self: @ContractState) -> ContractAddress {
            self.ekubo_oracle_adapter.get_oracle_extension().contract_address
        }

        fn get_quote_tokens(self: @ContractState) -> Span<QuoteTokenInfo> {
            self.ekubo_oracle_adapter.get_quote_tokens()
        }

        fn get_twap_duration(self: @ContractState) -> u64 {
            self.ekubo_oracle_adapter.get_twap_duration()
        }

        fn set_oracle_extension(ref self: ContractState, oracle_extension: ContractAddress) {
            self.access_control.assert_has_role(ekubo_roles::SET_ORACLE_EXTENSION);

            self.ekubo_oracle_adapter.set_oracle_extension(oracle_extension);
        }

        fn set_quote_tokens(ref self: ContractState, quote_tokens: Span<ContractAddress>) {
            self.access_control.assert_has_role(ekubo_roles::SET_QUOTE_TOKENS);

            self.ekubo_oracle_adapter.set_quote_tokens(quote_tokens);
        }

        fn set_twap_duration(ref self: ContractState, twap_duration: u64) {
            self.access_control.assert_has_role(ekubo_roles::SET_TWAP_DURATION);

            self.ekubo_oracle_adapter.set_twap_duration(twap_duration);
        }
    }

    //
    // External oracle functions
    //

    #[abi(embed_v0)]
    impl IOracleImpl of IOracle<ContractState> {
        fn get_name(self: @ContractState) -> felt252 {
            'Ekubo'
        }

        fn get_oracles(self: @ContractState) -> Span<ContractAddress> {
            array![self.ekubo_oracle_adapter.get_oracle_extension().contract_address].span()
        }

        fn fetch_prices(ref self: ContractState, assets: Span<AssetInfo>) -> Span<Result<Wad, felt252>> {
            // The pessimistic quote: the median across quote tokens of the spot quotes and of
            // the long (stored `twap_duration`) quotes separately, then the lower of the two
            // medians — the pessimistic of two venue-consensus prices, mirroring the Pragma
            // min(spot, TWAP) construction. A zero (missing) quote participates in its
            // duration's median unchanged (median of {0, a, b} = min(a, b)), so a single dead
            // pair cannot poison the other duration; a zero result means at least two quotes
            // of one duration are missing — no usable quote.
            let mut quotes_per_asset: Span<Span<(Wad, Wad, Wad)>> = self
                .ekubo_oracle_adapter
                .get_quotes_for_durations(assets, self.quote_durations());

            let mut prices: Array<Result<Wad, felt252>> = Default::default();
            for asset in assets {
                let quotes_per_duration: Span<(Wad, Wad, Wad)> = *quotes_per_asset.pop_front().unwrap();
                let spot_quotes: (Wad, Wad, Wad) = *quotes_per_duration.at(0);
                let long_quotes: (Wad, Wad, Wad) = *quotes_per_duration.at(1);
                let median_price: Wad = min(median_of_three(spot_quotes), median_of_three(long_quotes));

                let price: Result<Wad, felt252> = if median_price.is_zero() {
                    self
                        .emit(
                            InvalidPriceUpdate {
                                yang: *asset.address,
                                spot_quotes: quotes_as_span(spot_quotes),
                                long_quotes: quotes_as_span(long_quotes),
                            },
                        );
                    Result::Err('EKB: Invalid price update')
                } else {
                    Result::Ok(median_price)
                };
                prices.append(price);
            }
            prices.span()
        }
    }

    //
    // External cache function
    //

    #[abi(embed_v0)]
    impl IEkuboOracleImpl of IEkuboOracle<ContractState> {
        // Clearing only makes the next batch read the extension again, so any caller may clear
        fn clear_cached_oracle_token_prices(ref self: ContractState) {
            let durations: Span<u64> = self.quote_durations();
            self.ekubo_oracle_adapter.clear_cached_oracle_token_prices(durations);
        }
    }

    //
    // External reference view
    //

    #[abi(embed_v0)]
    impl IEkuboReferencePoolImpl of IEkuboReferencePool<ContractState> {
        fn get_pair_prices(self: @ContractState, pairs: Span<TokenPair>, duration: u64) -> Span<Wad> {
            let oracle_extension: IEkuboOracleExtensionDispatcher = self.ekubo_oracle_adapter.get_oracle_extension();

            let mut prices: Array<Wad> = Default::default();
            for pair in pairs {
                let TokenPair { asset, asset_decimals, counterpart, counterpart_decimals }: TokenPair = *pair;
                let price_x128: u256 = oracle_extension.get_price_x128_over_last(asset, counterpart, duration);
                prices.append(convert_ekubo_oracle_price_to_wad(price_x128, asset_decimals, counterpart_decimals));
            }
            prices.span()
        }
    }

    //
    // Internal functions
    //

    #[generate_trait]
    impl EkuboInternalFunctions of EkuboInternalFunctionsTrait {
        // The spot window and the stored TWAP duration, at which every batch is quoted and its prices cached
        fn quote_durations(self: @ContractState) -> Span<u64> {
            array![SPOT_TWAP_DURATION, self.ekubo_oracle_adapter.get_twap_duration()].span()
        }
    }

    // The failure event's payload: one duration's three quotes, in quote-token order
    fn quotes_as_span(quotes: (Wad, Wad, Wad)) -> Span<Wad> {
        let (first, second, third): (Wad, Wad, Wad) = quotes;

        array![first, second, third].span()
    }
}
