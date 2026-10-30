use opus::types::pragma::PairSettings;
use starknet::ContractAddress;
use wadray::Ray;

#[starknet::interface]
pub trait IIndependentOracle<TContractState> {
    // getters
    fn get_asset_config(self: @TContractState, asset: ContractAddress) -> (PairSettings, Ray, u64);
    fn get_ekubo_oracle(self: @TContractState) -> ContractAddress;
    fn get_freshness(self: @TContractState) -> u64;
    fn get_spot_oracle(self: @TContractState) -> ContractAddress;
    fn get_twap_oracle(self: @TContractState) -> ContractAddress;
    // setters
    fn set_asset_config(
        ref self: TContractState, asset: ContractAddress, pair_settings: PairSettings, epsilon: Ray, stale_budget: u64,
    );
    fn set_ekubo_oracle(ref self: TContractState, ekubo_oracle: ContractAddress);
    fn set_freshness(ref self: TContractState, freshness: u64);
}

// Class adapter for Independent yangs: assets with an off-chain (Pragma) feed and an Ekubo
// cross-check. The Pragma leg is folded in (only Independent assets have a feed); the Ekubo
// leg is read from the standalone pessimistic `ekubo` oracle by address.
#[starknet::contract]
pub mod independent_oracle {
    use access_control::access_control_component;
    use core::cmp::min;
    use core::num::traits::Zero;
    use opus::external::interfaces::{
        IPragmaSpotOracleDispatcher, IPragmaSpotOracleDispatcherTrait, IPragmaTwapOracleDispatcher,
        IPragmaTwapOracleDispatcherTrait,
    };
    use opus::external::roles::independent_oracle_roles;
    use opus::interfaces::IClassOracle::IClassOracle;
    use opus::interfaces::IOracle::{IOracleDispatcher, IOracleDispatcherTrait};
    use opus::types::Directive;
    use opus::types::pragma::{AggregationMode, DataType, PairSettings, PragmaPricesResponse};
    use opus::utils::math::{deviation_exceeds, fixed_point_to_wad};
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess, StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_block_timestamp};
    use wadray::{RAY_PERCENT, Ray, Wad};
    use super::IIndependentOracle;

    //
    // Constants
    //

    // Keep v1's pessimistic 7-day Pragma TWAP leg
    pub const PRAGMA_TWAP_DURATION: u64 = 7 * 24 * 60 * 60;

    // there are sanity bounds for settable values, i.e. they can never
    // be set outside of this hardcoded range
    // the range is [lower, upper]
    pub const FRESHNESS_LOWER_BOUND: u64 = 60; // 1 minute
    pub const FRESHNESS_UPPER_BOUND: u64 = 4 * 60 * 60; // 4 hours * 60 minutes * 60 seconds
    pub const SOURCES_LOWER_BOUND: u32 = 1;
    pub const SOURCES_UPPER_BOUND: u32 = 13;
    // Bounds for the per-asset source-agreement tolerance epsilon (ray)
    pub const EPSILON_LOWER_BOUND: u128 = RAY_PERCENT; // 1%
    pub const EPSILON_UPPER_BOUND: u128 = 10 * RAY_PERCENT; // 10%
    // Bounds for the per-asset stale-witness budget: how long an invalid Pragma reading
    // may keep testifying (vetoing upward moves) before it is considered too old
    pub const STALE_BUDGET_LOWER_BOUND: u64 = 24 * 60 * 60; // 1 day
    pub const STALE_BUDGET_UPPER_BOUND: u64 = 48 * 60 * 60; // 2 days

    //
    // Components
    //

    component!(path: access_control_component, storage: access_control, event: AccessControlEvent);

    #[abi(embed_v0)]
    impl AccessControlPublic = access_control_component::AccessControl<ContractState>;
    impl AccessControlHelpers = access_control_component::AccessControlHelpers<ContractState>;

    //
    // Storage
    //

    #[storage]
    struct Storage {
        // components
        #[substorage(v0)]
        access_control: access_control_component::Storage,
        // interface to the spot Pragma oracle contract
        spot_oracle: IPragmaSpotOracleDispatcher,
        // interface to the twap Pragma oracle contract
        twap_oracle: IPragmaTwapOracleDispatcher,
        // the standalone pessimistic Ekubo oracle
        ekubo_oracle: IOracleDispatcher,
        // `freshness` is the maximum number of seconds between block timestamp and
        // the last update timestamp (as reported by Pragma) for which we consider a
        // price update valid
        freshness: u64,
        // A mapping between an asset's address and its pair settings in Pragma
        // (asset address) -> (PairSettings struct)
        pair_settings: Map<ContractAddress, PairSettings>,
        // Per-asset source-agreement tolerance (ray)
        epsilon: Map<ContractAddress, Ray>,
        // Per-asset stale-witness budget in seconds (T_stale_max)
        stale_budget: Map<ContractAddress, u64>,
    }

    //
    // Events
    //

    #[event]
    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub enum Event {
        AccessControlEvent: access_control_component::Event,
        AgreementOverride: AgreementOverride,
        AssetConfigUpdated: AssetConfigUpdated,
        EkuboOracleUpdated: EkuboOracleUpdated,
        FreshnessUpdated: FreshnessUpdated,
        InvalidSpotPriceUpdate: InvalidSpotPriceUpdate,
        WitnessStale: WitnessStale,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct AgreementOverride {
        #[key]
        pub asset: ContractAddress,
        pub pragma: Wad,
        pub ekubo: Wad,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct AssetConfigUpdated {
        pub asset: ContractAddress,
        pub pair_settings: PairSettings,
        pub epsilon: Ray,
        pub stale_budget: u64,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct EkuboOracleUpdated {
        pub old: ContractAddress,
        pub new: ContractAddress,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct FreshnessUpdated {
        pub old_freshness: u64,
        pub new_freshness: u64,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct InvalidSpotPriceUpdate {
        #[key]
        pub pair_id: felt252,
        pub aggregation_mode: AggregationMode,
        pub price: Wad,
        pub pragma_last_updated_ts: u64,
        pub pragma_num_sources: u32,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct WitnessStale {
        #[key]
        pub asset: ContractAddress,
        pub age: u64,
        pub vetoed: bool,
    }

    //
    // Constructor
    //

    #[constructor]
    fn constructor(
        ref self: ContractState,
        admin: ContractAddress,
        spot_oracle: ContractAddress,
        twap_oracle: ContractAddress,
        ekubo_oracle: ContractAddress,
        freshness: u64,
    ) {
        self.access_control.initializer(admin, Option::Some(independent_oracle_roles::ADMIN));

        assert(ekubo_oracle.is_non_zero(), 'IND: Zero ekubo oracle');
        assert(
            FRESHNESS_LOWER_BOUND <= freshness && freshness <= FRESHNESS_UPPER_BOUND, 'IND: Freshness out of bounds',
        );

        self.spot_oracle.write(IPragmaSpotOracleDispatcher { contract_address: spot_oracle });
        self.twap_oracle.write(IPragmaTwapOracleDispatcher { contract_address: twap_oracle });
        self.ekubo_oracle.write(IOracleDispatcher { contract_address: ekubo_oracle });
        self.freshness.write(freshness);

        self.emit(FreshnessUpdated { old_freshness: 0, new_freshness: freshness });
        self.emit(EkuboOracleUpdated { old: Zero::zero(), new: ekubo_oracle });
    }

    //
    // External IndependentOracle functions
    //

    #[abi(embed_v0)]
    impl IIndependentOracleImpl of IIndependentOracle<ContractState> {
        fn get_asset_config(self: @ContractState, asset: ContractAddress) -> (PairSettings, Ray, u64) {
            (self.pair_settings.read(asset), self.epsilon.read(asset), self.stale_budget.read(asset))
        }

        fn get_ekubo_oracle(self: @ContractState) -> ContractAddress {
            self.ekubo_oracle.read().contract_address
        }

        fn get_freshness(self: @ContractState) -> u64 {
            self.freshness.read()
        }

        fn get_spot_oracle(self: @ContractState) -> ContractAddress {
            self.spot_oracle.read().contract_address
        }

        fn get_twap_oracle(self: @ContractState) -> ContractAddress {
            self.twap_oracle.read().contract_address
        }

        fn set_asset_config(
            ref self: ContractState,
            asset: ContractAddress,
            pair_settings: PairSettings,
            epsilon: Ray,
            stale_budget: u64,
        ) {
            self.access_control.assert_has_role(independent_oracle_roles::SET_ASSET_CONFIG);
            assert(pair_settings.pair_id != 0, 'IND: Invalid pair ID');
            assert(asset.is_non_zero(), 'IND: Invalid asset address');

            assert(
                SOURCES_LOWER_BOUND <= pair_settings.sources && pair_settings.sources <= SOURCES_UPPER_BOUND,
                'IND: Sources out of bounds',
            );

            let epsilon_val: u128 = epsilon.into();
            assert(
                EPSILON_LOWER_BOUND <= epsilon_val && epsilon_val <= EPSILON_UPPER_BOUND, 'IND: Epsilon out of bounds',
            );
            assert(
                STALE_BUDGET_LOWER_BOUND <= stale_budget && stale_budget <= STALE_BUDGET_UPPER_BOUND,
                'IND: Budget out of bounds',
            );

            // doing a sanity check if Pragma actually offers a price feed
            // of the requested asset and if it's suitable for our needs

            let response: PragmaPricesResponse = self
                .spot_oracle
                .read()
                .get_data(DataType::SpotEntry(pair_settings.pair_id), pair_settings.aggregation_mode);
            // Pragma returns 0 decimals for an unknown pair ID
            assert(response.decimals.is_non_zero(), 'IND: Spot unknown pair ID');
            assert(response.decimals <= 18, 'IND: Spot too many decimals');

            let start_time: u64 = get_block_timestamp() - PRAGMA_TWAP_DURATION;
            let (_, decimals) = self
                .twap_oracle
                .read()
                .calculate_twap(
                    DataType::SpotEntry(pair_settings.pair_id),
                    pair_settings.aggregation_mode,
                    PRAGMA_TWAP_DURATION,
                    start_time,
                );
            assert(decimals.is_non_zero(), 'IND: TWAP unknown pair ID');
            assert(decimals <= 18, 'IND: TWAP too many decimals');

            self.pair_settings.write(asset, pair_settings);
            self.epsilon.write(asset, epsilon);
            self.stale_budget.write(asset, stale_budget);

            self.emit(AssetConfigUpdated { asset, pair_settings, epsilon, stale_budget });
        }

        fn set_ekubo_oracle(ref self: ContractState, ekubo_oracle: ContractAddress) {
            self.access_control.assert_has_role(independent_oracle_roles::SET_EKUBO_ORACLE);
            assert(ekubo_oracle.is_non_zero(), 'IND: Zero ekubo oracle');

            let old: ContractAddress = self.ekubo_oracle.read().contract_address;
            self.ekubo_oracle.write(IOracleDispatcher { contract_address: ekubo_oracle });

            self.emit(EkuboOracleUpdated { old, new: ekubo_oracle });
        }

        fn set_freshness(ref self: ContractState, freshness: u64) {
            self.access_control.assert_has_role(independent_oracle_roles::SET_FRESHNESS);
            assert(
                FRESHNESS_LOWER_BOUND <= freshness && freshness <= FRESHNESS_UPPER_BOUND,
                'IND: Freshness out of bounds',
            );

            let old_freshness: u64 = self.freshness.read();
            self.freshness.write(freshness);

            self.emit(FreshnessUpdated { old_freshness, new_freshness: freshness });
        }
    }

    //
    // External class oracle functions
    //

    #[abi(embed_v0)]
    impl IClassOracleImpl of IClassOracle<ContractState> {
        fn get_name(self: @ContractState) -> felt252 {
            'Independent'
        }

        fn fetch(ref self: ContractState, asset: ContractAddress) -> Result<(Wad, Directive), felt252> {
            let pair_settings: PairSettings = self.pair_settings.read(asset);
            if pair_settings.pair_id.is_zero() {
                // loop-safe: an unknown asset is the Seer's cue to skip, not a panic
                return Result::Err('IND: Unknown asset');
            }

            // The raw spot reading is always taken: even an invalid reading serves as the
            // stale witness baseline
            let spot_response: PragmaPricesResponse = self
                .spot_oracle
                .read()
                .get_data(DataType::SpotEntry(pair_settings.pair_id), pair_settings.aggregation_mode);
            let spot_price: Wad = fixed_point_to_wad(spot_response.price, spot_response.decimals.try_into().unwrap());
            let valid: bool = self.is_valid_price_update(spot_response, pair_settings.sources);

            // An erroring Ekubo leg means "leg unavailable", not a hard failure
            let ekubo_price: Wad = match self.ekubo_oracle.read().fetch_price(asset) {
                Result::Ok(price) => price,
                Result::Err(_) => Zero::zero(),
            };

            let epsilon: Ray = self.epsilon.read(asset);

            if valid {
                let twap_price: Wad = self.fetch_twap_price(pair_settings);
                let pragma_price: Wad = min(spot_price, twap_price);

                if ekubo_price.is_zero() {
                    // listing invariant (every Independent yang has an Ekubo pool) violated;
                    // defensive: price from Pragma, but never exempt from the guard
                    return Result::Ok((pragma_price, Directive::BoundDissent));
                }
                if !deviation_exceeds(ekubo_price, pragma_price, epsilon) {
                    self.emit(AgreementOverride { asset, pragma: pragma_price, ekubo: ekubo_price });
                    return Result::Ok((pragma_price, Directive::Exempt));
                }
                // the candidate is ALWAYS Pragma on dissent
                Result::Ok((pragma_price, Directive::BoundDissent))
            } else {
                self
                    .emit(
                        InvalidSpotPriceUpdate {
                            pair_id: pair_settings.pair_id,
                            aggregation_mode: pair_settings.aggregation_mode,
                            price: spot_price,
                            pragma_last_updated_ts: spot_response.last_updated_timestamp,
                            pragma_num_sources: spot_response.num_sources_aggregated,
                        },
                    );

                if ekubo_price.is_zero() {
                    return Result::Err('IND: No usable price');
                }

                let block_timestamp: u64 = get_block_timestamp();
                let age: u64 = if block_timestamp > spot_response.last_updated_timestamp {
                    block_timestamp - spot_response.last_updated_timestamp
                } else {
                    0
                };

                if age <= self.stale_budget.read(asset) {
                    // the stale reading still testifies: an Ekubo price that deviates beyond
                    // epsilon from Pragma's own (invalid) reading is vetoed from moving up
                    let vetoed: bool = deviation_exceeds(ekubo_price, spot_price, epsilon);
                    self.emit(WitnessStale { asset, age, vetoed });
                    let directive: Directive = if vetoed {
                        Directive::BoundDegraded
                    } else {
                        Directive::BoundDissent
                    };
                    return Result::Ok((ekubo_price, directive));
                }

                // witness too old to testify
                self.emit(WitnessStale { asset, age, vetoed: false });
                Result::Ok((ekubo_price, Directive::BoundDissent))
            }
        }
    }

    //
    // Internal functions
    //

    #[generate_trait]
    impl IndependentOracleInternalFunctions of IndependentOracleInternalFunctionsTrait {
        fn fetch_twap_price(self: @ContractState, pair_settings: PairSettings) -> Wad {
            let start_time: u64 = get_block_timestamp() - PRAGMA_TWAP_DURATION;
            let (twap, decimals) = self
                .twap_oracle
                .read()
                .calculate_twap(
                    DataType::SpotEntry(pair_settings.pair_id),
                    pair_settings.aggregation_mode,
                    PRAGMA_TWAP_DURATION,
                    start_time,
                );
            fixed_point_to_wad(twap, decimals.try_into().unwrap())
        }

        fn is_valid_price_update(self: @ContractState, update: PragmaPricesResponse, sources: u32) -> bool {
            let freshness: u64 = self.freshness.read();

            // check if the update is from enough sources
            let has_enough_sources = sources <= update.num_sources_aggregated;

            // it is possible that the last_updated_ts is greater than the block_timestamp (in other words,
            // it is from the future from the chain's perspective), because the update timestamp is coming
            // from a data publisher while the block timestamp from the sequencer, they can be out of sync
            //
            // in such a case, we base the whole validity check only on the number of sources and we trust
            // Pragma with regards to data freshness - they have a check in place where they discard
            // updates that are too far in the future
            //
            // we considered having our own "too far in the future" check but that could lead to us
            // discarding updates in cases where just a single publisher would push updates with future
            // timestamp; that could be disastrous as we would have stale prices
            let block_timestamp = get_block_timestamp();
            let last_updated_timestamp: u64 = update.last_updated_timestamp;

            if block_timestamp <= last_updated_timestamp {
                return has_enough_sources;
            }

            // the result of `block_timestamp - last_updated_timestamp` can
            // never be negative if the code reaches here
            let is_fresh = (block_timestamp - last_updated_timestamp) <= freshness;

            has_enough_sources && is_fresh
        }
    }
}
