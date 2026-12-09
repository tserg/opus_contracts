use opus::types::{AssetInfo, RawPrices, TokenPair};
use wadray::Wad;

#[starknet::interface]
pub trait IEkuboOracle<TContractState> {
    // The raw prices of each of `assets` in one call: the result at index i belongs to `assets[i]`. Any pessimism is
    // applied within the class adapter that fetches them. The caller supplies each asset's decimals, so pricing makes
    // no token calls
    fn fetch_raw_prices(ref self: TContractState, assets: Span<AssetInfo>) -> Span<RawPrices>;
    // The raw prices of `assets`, as `fetch_raw_prices` returns them, and in the same call the extension's price of
    // each pair's `asset` in its `counterpart`'s terms over `duration`, in input order: the Native adapter's pricing
    // and agreement legs. The counterpart may be any token, not just a configured quote token, and the caller supplies
    // both tokens' decimals, so pricing a pair makes no token calls
    fn fetch_raw_prices_and_pair_prices(
        ref self: TContractState, assets: Span<AssetInfo>, pairs: Span<TokenPair>, duration: u64,
    ) -> (Span<RawPrices>, Span<Wad>);
    // Clears the oracle token's median prices cached by an update's class batches; the Seer calls it once its batches
    // are done
    fn clear_oracle_token_prices(ref self: TContractState);
}

#[starknet::contract]
pub mod ekubo {
    use access_control::access_control_component;
    use core::num::traits::Zero;
    use opus::external::interfaces::IEkuboOracleExtensionDispatcher;
    use opus::external::roles::ekubo_roles;
    use opus::types::{AssetInfo, QuoteTokenInfo, RawPrices, TokenPair};
    use opus::utils::ekubo_oracle_adapter::{IEkuboOracleAdapter, ekubo_oracle_adapter_component};
    use opus::utils::math::checked_convert_ekubo_oracle_price_to_wad;
    use starknet::ContractAddress;
    use wadray::Wad;
    use super::IEkuboOracle;

    //
    // Constants
    //

    // The duration in seconds of the window treated as "spot" in a raw price; the TWAP window is the
    // stored `twap_duration`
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
    }

    //
    // Constructor
    //

    #[constructor]
    fn constructor(
        ref self: ContractState,
        admin: ContractAddress,
        oracle_extension: ContractAddress,
        ekubo_core: ContractAddress,
        twap_duration: u64,
        quote_tokens: Span<ContractAddress>,
    ) {
        self.access_control.initializer(admin, Option::Some(ekubo_roles::ADMIN));

        self.ekubo_oracle_adapter.set_oracle_extension(oracle_extension);
        self.ekubo_oracle_adapter.set_ekubo_core(ekubo_core);
        self.ekubo_oracle_adapter.set_twap_duration(twap_duration);
        self.ekubo_oracle_adapter.set_quote_tokens(quote_tokens);
    }

    //
    // External Ekubo oracle adapter functions
    //

    #[abi(embed_v0)]
    impl IEkuboOracleAdapterImpl of IEkuboOracleAdapter<ContractState> {
        fn get_ekubo_core(self: @ContractState) -> ContractAddress {
            self.ekubo_oracle_adapter.get_ekubo_core().contract_address
        }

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
    // External Ekubo oracle functions
    //

    #[abi(embed_v0)]
    impl IEkuboOracleImpl of IEkuboOracle<ContractState> {
        fn fetch_raw_prices(ref self: ContractState, assets: Span<AssetInfo>) -> Span<RawPrices> {
            let median_quotes_per_asset: Span<Span<Wad>> = self
                .ekubo_oracle_adapter
                .get_median_quotes_for_durations(assets, self.quote_durations());

            let mut raw_prices: Array<RawPrices> = Default::default();
            for median_quotes in median_quotes_per_asset {
                let median_quotes: Span<Wad> = *median_quotes;
                raw_prices.append(RawPrices { spot: *median_quotes.at(0), twap: *median_quotes.at(1) });
            }
            raw_prices.span()
        }

        fn fetch_raw_prices_and_pair_prices(
            ref self: ContractState, assets: Span<AssetInfo>, pairs: Span<TokenPair>, duration: u64,
        ) -> (Span<RawPrices>, Span<Wad>) {
            let raw_prices: Span<RawPrices> = self.fetch_raw_prices(assets);

            let oracle_extension: IEkuboOracleExtensionDispatcher = self.ekubo_oracle_adapter.get_oracle_extension();
            let mut pair_prices: Array<Wad> = Default::default();
            for pair in pairs {
                let TokenPair { asset, asset_decimals, counterpart, counterpart_decimals }: TokenPair = *pair;
                // A failed read answers zero, as the component's `price_x128` describes, which the Native adapter's
                // agreement check reads as a divergence
                let price_x128: u256 = self
                    .ekubo_oracle_adapter
                    .price_x128(oracle_extension, asset, counterpart, duration);
                let pair_price: Wad = checked_convert_ekubo_oracle_price_to_wad(
                    price_x128, asset_decimals, counterpart_decimals,
                )
                    .unwrap_or(Zero::zero());

                if pair_price.is_zero() {
                    self.ekubo_oracle_adapter.log_unusable_quote_leg(asset, counterpart, duration, price_x128);
                }

                pair_prices.append(pair_price);
            }

            (raw_prices, pair_prices.span())
        }

        // Clearing only makes the next batch read the extension again, so any caller may clear
        fn clear_oracle_token_prices(ref self: ContractState) {
            let durations: Span<u64> = self.quote_durations();
            self.ekubo_oracle_adapter.clear_oracle_token_prices(durations);
        }
    }

    //
    // Internal functions
    //

    #[generate_trait]
    impl EkuboInternalFunctions of EkuboInternalFunctionsTrait {
        // The spot window and the stored TWAP duration, at which every batch is quoted and the oracle token's median
        // prices are cached
        fn quote_durations(self: @ContractState) -> Span<u64> {
            array![SPOT_TWAP_DURATION, self.ekubo_oracle_adapter.get_twap_duration()].span()
        }
    }
}
