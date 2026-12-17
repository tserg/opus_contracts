use opus::types::pragma::{PairSettings, PriceValidityThresholds};
use starknet::ContractAddress;
use wadray::Ray;

#[starknet::interface]
pub trait IIndependentAdapter<TContractState> {
    // getters
    fn get_ekubo_oracle(self: @TContractState) -> ContractAddress;
    fn get_epsilon(self: @TContractState) -> Ray;
    fn get_pair_settings(self: @TContractState, asset: ContractAddress) -> PairSettings;
    fn get_price_validity_thresholds(self: @TContractState) -> PriceValidityThresholds;
    fn get_spot_oracle(self: @TContractState) -> ContractAddress;
    fn get_twap_oracle(self: @TContractState) -> ContractAddress;
    // setters
    fn set_ekubo_oracle(ref self: TContractState, ekubo_oracle: ContractAddress);
    fn set_pair_settings(ref self: TContractState, asset: ContractAddress, pair_settings: PairSettings);
    fn set_price_validity_thresholds(ref self: TContractState, freshness: u64, sources: u32);
    fn set_epsilon(ref self: TContractState, epsilon: Ray);
    // external
    // Reads the TWAP of `asset`'s pair into the reading that `fetch` reuses, for anyone and in a transaction of
    // its own. One `fetch` reads windows of at most `MAX_TWAP_CHECKPOINTS_PER_FETCH` checkpoints in all, and a pair
    // whose window does not fit what is left prices from its spot price alone through the guard, so keepers
    // refresh each asset whose reading is not current before they send a price update
    fn refresh_twap_reading(ref self: TContractState, asset: ContractAddress);
    // view
    fn is_twap_reading_current(self: @TContractState, asset: ContractAddress) -> bool;
}

// Class adapter for Independent yangs: assets with an off-chain (Pragma) feed and an Ekubo
// cross-check.
#[starknet::contract]
pub mod independent_adapter {
    use access_control::access_control_component;
    use core::cmp::min;
    use core::num::traits::Zero;
    use opus::external::ekubo::{IEkuboOracleDispatcher, IEkuboOracleDispatcherTrait};
    use opus::external::interfaces::{
        IPragmaSpotOracleDispatcher, IPragmaSpotOracleDispatcherTrait, IPragmaTwapOracleDispatcher,
        IPragmaTwapOracleDispatcherTrait,
    };
    use opus::external::roles::independent_adapter_roles;
    use opus::interfaces::IClassAdapter::IClassAdapter;
    use opus::interfaces::IERC20::{IERC20Dispatcher, IERC20DispatcherTrait};
    use opus::types::pragma::{
        AggregationMode, Checkpoint, DataType, IndependentAssetConfig, PairSettings, PragmaPricesResponse,
        PriceValidityThresholds, TwapReading,
    };
    use opus::types::{AssetInfo, BoundDirective, ClassAdapterPrice, RawPrices};
    use opus::utils::math::{checked_pragma_price_to_wad, deviation_exceeds};
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess, StoragePointerWriteAccess,
    };
    use starknet::syscalls::call_contract_syscall;
    use starknet::{ContractAddress, SyscallResult, get_block_timestamp};
    use wadray::{RAY_PERCENT, Ray, WAD_DECIMALS, Wad};
    use super::IIndependentAdapter;

    //
    // Constants
    //

    pub const PRAGMA_TWAP_DURATION: u64 = 7 * 24 * 60 * 60;

    // Pragma's TWAP reads each checkpoint in its window with a call of its own, and
    // anyone may add a checkpoint every two seconds, so a flooded window could take more gas than a
    // transaction may use. A window with more checkpoints after its first is not read.
    pub const MAX_TWAP_WINDOW_CHECKPOINTS: u64 = 200;

    // One update reads every pair's window in the same transaction, so the windows that one `fetch` reads
    // share a budget as well: a pair whose window does not fit what is left of it is not read, and
    // `refresh_twap_reading` reads it in a transaction of its own. Two windows at the cap fit, and an update
    // that reads them with every other window flooded stays within a transaction's limits on a fork of
    // mainnet (`test_seer_fork`)
    pub const MAX_TWAP_CHECKPOINTS_PER_FETCH: u64 = 2 * MAX_TWAP_WINDOW_CHECKPOINTS;

    // there are sanity bounds for settable values, i.e. they can never
    // be set outside of this hardcoded range
    // the range is [lower, upper]
    pub const FRESHNESS_LOWER_BOUND: u64 = 60; // 1 minute
    pub const FRESHNESS_UPPER_BOUND: u64 = 4 * 60 * 60; // 4 hours * 60 minutes * 60 seconds

    pub const SOURCES_LOWER_BOUND: u32 = 3;
    pub const SOURCES_UPPER_BOUND: u32 = 13;

    // Bounds for the source-agreement tolerance epsilon (ray), shared by all independent assets
    pub const EPSILON_LOWER_BOUND: u128 = RAY_PERCENT; // 1%
    pub const EPSILON_UPPER_BOUND: u128 = 10 * RAY_PERCENT; // 10%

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
        // the standalone Ekubo oracle
        ekubo_oracle: IEkuboOracleDispatcher,
        // values used to determine if we consider a price update from the spot
        // oracle fresh or stale:
        // `freshness` is the maximum number of seconds between block timestamp and
        // the last update timestamp (as reported by Pragma) for which we consider a
        // price update valid
        // `sources` is the minimum number of data publishers used to aggregate the
        // price value
        price_validity_thresholds: PriceValidityThresholds,
        // A mapping between an asset's address and its pair settings in Pragma, with the asset's
        // decimals, read from the token once at configuration so that pricing makes no token calls
        // (asset address) -> (IndependentAssetConfig struct)
        asset_config: Map<ContractAddress, IndependentAssetConfig>,
        // Each pair's last TWAP, with what it stands on
        // ((pair ID, aggregation mode)) -> (TwapReading struct)
        twap_readings: Map<(felt252, AggregationMode), TwapReading>,
        // Source-agreement tolerance (ray), shared by all independent assets; the single
        // tolerance of this adapter — it gates the Exempt path (and nothing else)
        epsilon: Ray,
    }

    //
    // Events
    //

    #[event]
    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub enum Event {
        AccessControlEvent: access_control_component::Event,
        EkuboOracleUpdated: EkuboOracleUpdated,
        EpsilonExceeded: EpsilonExceeded,
        EpsilonUpdated: EpsilonUpdated,
        InvalidEkuboPriceUpdate: InvalidEkuboPriceUpdate,
        InvalidSpotPriceUpdate: InvalidSpotPriceUpdate,
        InvalidTwapUpdate: InvalidTwapUpdate,
        PairSettingsUpdated: PairSettingsUpdated,
        PriceValidityThresholdsUpdated: PriceValidityThresholdsUpdated,
        TwapWindowCheckpointsExceeded: TwapWindowCheckpointsExceeded,
        TwapWindowEmpty: TwapWindowEmpty,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct PairSettingsUpdated {
        #[key]
        pub asset: ContractAddress,
        pub pair_settings: PairSettings,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct EpsilonUpdated {
        pub epsilon: Ray,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct EkuboOracleUpdated {
        pub old: ContractAddress,
        pub new: ContractAddress,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct InvalidEkuboPriceUpdate {
        #[key]
        pub asset: ContractAddress,
        pub spot_price: Wad,
        pub twap: Wad,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct EpsilonExceeded {
        #[key]
        pub asset: ContractAddress,
        pub pragma_spot_price: Wad,
        pub ekubo_spot_price: Wad,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct PriceValidityThresholdsUpdated {
        pub old_thresholds: PriceValidityThresholds,
        pub new_thresholds: PriceValidityThresholds,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct InvalidSpotPriceUpdate {
        #[key]
        pub pair_id: felt252,
        pub aggregation_mode: AggregationMode,
        pub pragma_price: u128,
        pub pragma_decimals: u32,
        pub pragma_last_updated_ts: u64,
        pub pragma_num_sources: u32,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct InvalidTwapUpdate {
        #[key]
        pub pair_id: felt252,
        pub aggregation_mode: AggregationMode,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct TwapWindowCheckpointsExceeded {
        #[key]
        pub pair_id: felt252,
        pub aggregation_mode: AggregationMode,
        pub window_start_index: u64,
        pub latest_checkpoint_index: u64,
        pub max_window_checkpoints: u64,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct TwapWindowEmpty {
        #[key]
        pub pair_id: felt252,
        pub aggregation_mode: AggregationMode,
        pub latest_checkpoint_index: u64,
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
        sources: u32,
        epsilon: Ray,
    ) {
        self.access_control.initializer(admin, Option::Some(independent_adapter_roles::ADMIN));

        assert(ekubo_oracle.is_non_zero(), 'IND: Zero ekubo oracle');

        self.spot_oracle.write(IPragmaSpotOracleDispatcher { contract_address: spot_oracle });
        self.twap_oracle.write(IPragmaTwapOracleDispatcher { contract_address: twap_oracle });
        self.ekubo_oracle.write(IEkuboOracleDispatcher { contract_address: ekubo_oracle });
        self.set_price_validity_thresholds_internal(freshness, sources);
        self.set_epsilon_internal(epsilon);

        self.emit(EkuboOracleUpdated { old: Zero::zero(), new: ekubo_oracle });
    }

    //
    // External IndependentAdapter functions
    //

    #[abi(embed_v0)]
    impl IIndependentAdapterImpl of IIndependentAdapter<ContractState> {
        fn get_pair_settings(self: @ContractState, asset: ContractAddress) -> PairSettings {
            self.asset_config.read(asset).pair_settings
        }

        fn get_epsilon(self: @ContractState) -> Ray {
            self.epsilon.read()
        }

        fn get_ekubo_oracle(self: @ContractState) -> ContractAddress {
            self.ekubo_oracle.read().contract_address
        }

        fn get_price_validity_thresholds(self: @ContractState) -> PriceValidityThresholds {
            self.price_validity_thresholds.read()
        }

        fn get_spot_oracle(self: @ContractState) -> ContractAddress {
            self.spot_oracle.read().contract_address
        }

        fn get_twap_oracle(self: @ContractState) -> ContractAddress {
            self.twap_oracle.read().contract_address
        }

        fn set_pair_settings(ref self: ContractState, asset: ContractAddress, pair_settings: PairSettings) {
            self.access_control.assert_has_role(independent_adapter_roles::SET_PAIR_SETTINGS);
            assert(pair_settings.pair_id.is_non_zero(), 'IND: Invalid pair ID');
            assert(asset.is_non_zero(), 'IND: Invalid asset address');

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
            let (_, decimals): (u128, u32) = self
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

            // `update_twap` locates the window's start on the spot oracle at every re-read, a search Pragma reverts
            // for a pair without a checkpoint at or before it. The window's start only moves on, so a pair whose
            // search answers here answers at every later update
            self
                .spot_oracle
                .read()
                .get_last_checkpoint_before(
                    DataType::SpotEntry(pair_settings.pair_id), start_time, pair_settings.aggregation_mode,
                );

            // A token's decimals are fixed at its deployment, so they are read once here; at
            // most 18, as for every token the oracle stack prices in wad
            let asset_decimals: u8 = IERC20Dispatcher { contract_address: asset }.decimals();
            assert(asset_decimals <= WAD_DECIMALS, 'IND: Too many decimals');

            // Every update prices the known assets' Ekubo legs in one call, which reverts for an asset the
            // extension cannot price and with it the update for every yang; a leg priced at zero leaves the
            // asset without its cross-check. Both fail here instead
            let RawPrices {
                spot: ekubo_spot_price, twap: ekubo_twap,
            }: RawPrices =
                *self
                    .ekubo_oracle
                    .read()
                    .fetch_raw_prices(array![AssetInfo { address: asset, decimals: asset_decimals }].span())
                    .at(0);
            assert(min(ekubo_spot_price, ekubo_twap).is_non_zero(), 'IND: Ekubo leg unavailable');

            self.asset_config.write(asset, IndependentAssetConfig { pair_settings, decimals: asset_decimals });

            self.emit(PairSettingsUpdated { asset, pair_settings });
        }

        fn set_epsilon(ref self: ContractState, epsilon: Ray) {
            self.access_control.assert_has_role(independent_adapter_roles::SET_EPSILON);
            self.set_epsilon_internal(epsilon);
        }

        fn set_ekubo_oracle(ref self: ContractState, ekubo_oracle: ContractAddress) {
            self.access_control.assert_has_role(independent_adapter_roles::SET_EKUBO_ORACLE);
            assert(ekubo_oracle.is_non_zero(), 'IND: Zero ekubo oracle');

            let old: ContractAddress = self.ekubo_oracle.read().contract_address;
            self.ekubo_oracle.write(IEkuboOracleDispatcher { contract_address: ekubo_oracle });

            self.emit(EkuboOracleUpdated { old, new: ekubo_oracle });
        }

        fn set_price_validity_thresholds(ref self: ContractState, freshness: u64, sources: u32) {
            self.access_control.assert_has_role(independent_adapter_roles::SET_PRICE_VALIDITY_THRESHOLDS);
            self.set_price_validity_thresholds_internal(freshness, sources);
        }

        fn refresh_twap_reading(ref self: ContractState, asset: ContractAddress) {
            let pair_settings: PairSettings = self.known_pair_settings(asset);
            let spot_oracle: IPragmaSpotOracleDispatcher = self.spot_oracle.read();
            let twap_oracle: IPragmaTwapOracleDispatcher = self.twap_oracle.read();

            self
                .update_twap(
                    spot_oracle, twap_oracle, pair_settings, get_block_timestamp(), MAX_TWAP_WINDOW_CHECKPOINTS,
                );
        }

        fn is_twap_reading_current(self: @ContractState, asset: ContractAddress) -> bool {
            let pair_settings: PairSettings = self.known_pair_settings(asset);
            let (latest_checkpoint_index, _): (u64, bool) = self
                .spot_oracle
                .read()
                .get_latest_checkpoint_index(
                    DataType::SpotEntry(pair_settings.pair_id), pair_settings.aggregation_mode,
                );
            let reading: TwapReading = self.twap_readings.read((pair_settings.pair_id, pair_settings.aggregation_mode));

            is_current_reading(reading, latest_checkpoint_index, get_block_timestamp())
        }
    }

    //
    // External oracle functions
    //

    #[abi(embed_v0)]
    impl IClassAdapterImpl of IClassAdapter<ContractState> {
        fn get_name(self: @ContractState) -> felt252 {
            'Independent'
        }

        fn fetch(ref self: ContractState, assets: Span<ContractAddress>) -> Span<Result<ClassAdapterPrice, felt252>> {
            // Only the Seer can call this function, as for the Native adapter, so the adapter's reports come
            // from price updates alone. The readings it stores do not depend on the caller: anyone can still
            // store one through `refresh_twap_reading` or by sending an update
            self.access_control.assert_has_role(independent_adapter_roles::FETCH);

            // An unknown asset is the Seer's cue to skip (loop-safe, not a panic) and needs no
            // Ekubo leg; the Ekubo legs of all known assets are priced in one call, with the
            // decimals cached at configuration. Assets sharing a Pragma pair share one reading, and
            // the median pairs are read in one call.
            let mut distinct_pairs: Array<PairSettings> = Default::default();
            let mut pair_index_per_asset: Array<Option<u32>> = Default::default();
            let mut known_assets: Array<AssetInfo> = Default::default();
            for asset in assets {
                let asset: ContractAddress = *asset;
                let asset_config: IndependentAssetConfig = self.asset_config.read(asset);
                let pair_settings: PairSettings = asset_config.pair_settings;
                if pair_settings.pair_id.is_zero() {
                    pair_index_per_asset.append(Option::None);
                    continue;
                }

                known_assets.append(AssetInfo { address: asset, decimals: asset_config.decimals });
                pair_index_per_asset.append(Option::Some(distinct_pair_index(ref distinct_pairs, pair_settings)));
            }

            let spot_oracle: IPragmaSpotOracleDispatcher = self.spot_oracle.read();
            let twap_oracle: IPragmaTwapOracleDispatcher = self.twap_oracle.read();
            let price_validity_thresholds: PriceValidityThresholds = self.price_validity_thresholds.read();
            let block_timestamp: u64 = get_block_timestamp();
            let mut twap_checkpoints_left: u64 = MAX_TWAP_CHECKPOINTS_PER_FETCH;

            // The raw spot readings are always taken: each one's validity picks its pair's path, and
            // an invalid reading is reported
            let mut spot_responses: Span<PragmaPricesResponse> = read_spot_responses(
                spot_oracle, distinct_pairs.span(),
            );

            // Each distinct pair's Pragma spot price and TWAP, and whether the TWAP is the pair's current window's,
            // or `None` if its reading is invalid or its magnitude unusable. A reading is converted only once it is
            // valid, and a conversion that overflows is reported as Pragma gave it, like an invalid one: the asset
            // prices from the Ekubo leg, and no conversion aborts the update for every yang
            let mut pragma_readings: Array<Option<(Wad, Wad, bool)>> = Default::default();
            for pair_settings in distinct_pairs {
                let spot_response: PragmaPricesResponse = *spot_responses.pop_front().unwrap();

                let spot_price: Option<Wad> = if is_valid_price_update(
                    spot_response, price_validity_thresholds, block_timestamp,
                ) {
                    checked_pragma_price_to_wad(spot_response.price, spot_response.decimals)
                } else {
                    Option::None
                };

                let pragma_reading: Option<(Wad, Wad, bool)> = match spot_price {
                    Option::Some(spot_price) => {
                        // The pessimistic price takes Pragma's TWAP, which holds each checkpoint's value until the
                        // next, and anyone may add a checkpoint at a time of their choosing, on as few sources as
                        // Pragma's threshold allows, so checkpoints timed at dips lower the TWAP. Every checkpoint
                        // still holds a price Pragma reported in the window. A check on the TWAP's gap below spot
                        // was excluded because the TWAP is expected to deviate from spot in most cases.
                        let (twap, is_current_twap, twap_checkpoints_read): (Wad, bool, u64) = self
                            .update_twap(
                                spot_oracle,
                                twap_oracle,
                                pair_settings,
                                block_timestamp,
                                min(MAX_TWAP_WINDOW_CHECKPOINTS, twap_checkpoints_left),
                            );

                        twap_checkpoints_left -= twap_checkpoints_read;

                        let twap_is_zero: bool = twap.is_zero();
                        if is_current_twap && twap_is_zero {
                            // A zero TWAP would zero the candidate while the spot prices decide
                            // agreement, so it could reach the Shrine unguarded under `Exempt`. A
                            // zero spot price remains a price: it never agrees with the Ekubo leg,
                            // so the guard walks it down under `Standard`
                            self
                                .emit(
                                    InvalidTwapUpdate {
                                        pair_id: pair_settings.pair_id,
                                        aggregation_mode: pair_settings.aggregation_mode,
                                    },
                                );

                            Option::None
                        } else if twap_is_zero {
                            // A pair without a TWAP: its window is unread (past the cap, past the budget, or
                            // without a checkpoint after its first) or its last reading is unusable. The spot
                            // price is the candidate alone, bounded by the guard however closely the venues agree
                            Option::Some((spot_price, spot_price, false))
                        } else {
                            // A candidate the current window's TWAP caps may be stored whole when the venues agree
                            Option::Some((spot_price, twap, is_current_twap))
                        }
                    },
                    Option::None => {
                        self
                            .emit(
                                InvalidSpotPriceUpdate {
                                    pair_id: pair_settings.pair_id,
                                    aggregation_mode: pair_settings.aggregation_mode,
                                    pragma_price: spot_response.price,
                                    pragma_decimals: spot_response.decimals,
                                    pragma_last_updated_ts: spot_response.last_updated_timestamp,
                                    pragma_num_sources: spot_response.num_sources_aggregated,
                                },
                            );

                        Option::None
                    },
                };
                pragma_readings.append(pragma_reading);
            }

            let epsilon: Ray = self.epsilon.read();

            let mut ekubo_raw_prices: Span<RawPrices> = if known_assets.is_empty() {
                array![].span()
            } else {
                self.ekubo_oracle.read().fetch_raw_prices(known_assets.span())
            };
            let mut results: Array<Result<ClassAdapterPrice, felt252>> = Default::default();
            let mut pair_index_per_asset: Span<Option<u32>> = pair_index_per_asset.span();
            for asset in assets {
                let asset: ContractAddress = *asset;
                let pair_index: u32 = match *pair_index_per_asset.pop_front().unwrap() {
                    Option::Some(pair_index) => pair_index,
                    Option::None => {
                        results.append(Result::Err('IND: Unknown asset'));
                        continue;
                    },
                };

                let RawPrices {
                    spot: ekubo_spot_price, twap: ekubo_twap,
                }: RawPrices = *ekubo_raw_prices.pop_front().unwrap();

                // The pessimistic of two venue-consensus prices, mirroring the Pragma leg's min(spot, TWAP). A zero
                // one means "leg unavailable", not a hard failure: at least two quotes of one window are missing
                let ekubo_price: Wad = min(ekubo_spot_price, ekubo_twap);
                let zero_ekubo_price: bool = ekubo_price.is_zero();
                if zero_ekubo_price {
                    self.emit(InvalidEkuboPriceUpdate { asset, spot_price: ekubo_spot_price, twap: ekubo_twap });
                }

                let result: Result<ClassAdapterPrice, felt252> = match *pragma_readings.at(pair_index) {
                    Option::Some((
                        pragma_spot_price, pragma_twap, has_current_twap,
                    )) => {
                        // Agreement is judged on the spot prices alone: each pessimistic price also takes a TWAP,
                        // and the two TWAPs' windows differ (7 days for Pragma), so they lag a move by different
                        // amounts
                        let directive: BoundDirective = if zero_ekubo_price {
                            // listing invariant (every Independent yang has an Ekubo pool) violated;
                            // defensive: price from Pragma, but never exempt from the guard
                            BoundDirective::Standard
                        } else if deviation_exceeds(ekubo_spot_price, pragma_spot_price, epsilon) {
                            // Dissent withholds the exemption and leaves the candidate at Pragma's price. An asset on a
                            // pair it shares, or priced by its vault's rate over its underlying's pair, keeps that
                            // price when its own market departs from it: its pools are too thin to set a price, and
                            // exposure caps and listing policy carry its depeg risk
                            self.emit(EpsilonExceeded { asset, pragma_spot_price, ekubo_spot_price });

                            BoundDirective::Standard
                        } else if has_current_twap {
                            // Spot agreement grants Exempt at any depth of the asset's Ekubo oracle pool, so moving a
                            // thin pool to match a wrong low Pragma print stores that print whole. A wrong Pragma print
                            // that passes validity is rare, and a depth check would cost an Ekubo Core read per asset
                            // at every update, more than it saves
                            BoundDirective::Exempt
                        } else {
                            // Only a candidate that takes its current window's TWAP may skip the guard: the spot
                            // price alone, for a pair without a TWAP, is bounded however closely the venues agree
                            BoundDirective::Standard
                        };

                        Result::Ok(
                            ClassAdapterPrice {
                                price: min(pragma_spot_price, pragma_twap), twap: pragma_twap, directive,
                            },
                        )
                    },
                    Option::None => {
                        if zero_ekubo_price {
                            Result::Err('IND: No usable price')
                        } else {
                            // No valid primary reading: the Ekubo candidate is a single unvalidated
                            // source, so it may never move the price up. The invalid reading is NOT
                            // consulted as a verification baseline — a sub-floor-sources price field
                            // is publisher-chosen, and agreeing with it must grant nothing.
                            //
                            // The candidate still moves the price down, and it falls with the Ekubo spot
                            // window alone: a dip of the asset's oracle pool takes the guard's down step per
                            // stored price for as long as the reading stays invalid, each step final for its
                            // interval unless an `Exempt` update follows in it. This is accepted, not
                            // overlooked: a price held through an invalid reading would leave a genuine fall
                            // unpriced, and collateral value is inflated for the period that the bounded
                            // price takes to catch up to the true price (`price_guard_component::bound_from`).
                            Result::Ok(
                                ClassAdapterPrice {
                                    price: ekubo_price, twap: ekubo_twap, directive: BoundDirective::UpFrozen,
                                },
                            )
                        }
                    },
                };
                results.append(result);
            }
            results.span()
        }
    }

    //
    // Internal functions
    //

    #[generate_trait]
    impl IndependentAdapterInternalFunctions of IndependentAdapterInternalFunctionsTrait {
        // Shared by the constructor and `set_epsilon`: validates and stores the global
        // epsilon, emitting `EpsilonUpdated`
        fn set_epsilon_internal(ref self: ContractState, epsilon: Ray) {
            let epsilon_val: u128 = epsilon.into();
            assert(
                EPSILON_LOWER_BOUND <= epsilon_val && epsilon_val <= EPSILON_UPPER_BOUND, 'IND: Epsilon out of bounds',
            );

            self.epsilon.write(epsilon);

            self.emit(EpsilonUpdated { epsilon });
        }

        // Shared by the constructor and `set_price_validity_thresholds`: validates and stores
        // the thresholds, emitting `PriceValidityThresholdsUpdated`
        fn set_price_validity_thresholds_internal(ref self: ContractState, freshness: u64, sources: u32) {
            assert(
                FRESHNESS_LOWER_BOUND <= freshness && freshness <= FRESHNESS_UPPER_BOUND,
                'IND: Freshness out of bounds',
            );
            assert(SOURCES_LOWER_BOUND <= sources && sources <= SOURCES_UPPER_BOUND, 'IND: Sources out of bounds');

            let old_thresholds: PriceValidityThresholds = self.price_validity_thresholds.read();
            let new_thresholds: PriceValidityThresholds = PriceValidityThresholds { freshness, sources };
            self.price_validity_thresholds.write(new_thresholds);

            self.emit(PriceValidityThresholdsUpdated { old_thresholds, new_thresholds });
        }

        fn known_pair_settings(self: @ContractState, asset: ContractAddress) -> PairSettings {
            let pair_settings: PairSettings = self.asset_config.read(asset).pair_settings;
            assert(pair_settings.pair_id.is_non_zero(), 'IND: Unknown asset');

            pair_settings
        }

        // A pair's TWAP depends only on the checkpoints at the two ends of its window, so its last reading
        // stands until Pragma adds a checkpoint or the window's start reaches the next one. A reading that no
        // longer stands is replaced by the window's TWAP if the window holds at least one and at most
        // `max_window_checkpoints` checkpoints after its first: Pragma's `calculate_twap` reverts for a window
        // without one ('Not enough data'), which a week without checkpoints for the pair leaves. Otherwise the
        // window is unread and returns no TWAP: the pair's spot price is then the candidate alone, bounded by
        // the guard at every update, since the last reading may have been stored by anyone at a moment of
        // their choosing.
        // Returns the TWAP, whether it is the current window's, and how many checkpoints after the window's
        // first it read, zero unless it read the window
        fn update_twap(
            ref self: ContractState,
            spot_oracle: IPragmaSpotOracleDispatcher,
            twap_oracle: IPragmaTwapOracleDispatcher,
            pair_settings: PairSettings,
            block_timestamp: u64,
            max_window_checkpoints: u64,
        ) -> (Wad, bool, u64) {
            let pair: (felt252, AggregationMode) = (pair_settings.pair_id, pair_settings.aggregation_mode);
            let data_type: DataType = DataType::SpotEntry(pair_settings.pair_id);
            let (latest_checkpoint_index, _): (u64, bool) = spot_oracle
                .get_latest_checkpoint_index(data_type, pair_settings.aggregation_mode);
            let last_reading: TwapReading = self.twap_readings.read(pair);
            if is_current_reading(last_reading, latest_checkpoint_index, block_timestamp) {
                return (last_reading.twap, true, 0);
            }

            // The window starts at the last checkpoint at or before `window_start`, so it moves on once
            // `window_start` reaches the next one
            let window_start: u64 = block_timestamp - PRAGMA_TWAP_DURATION;
            let (_, window_start_index): (Checkpoint, u64) = spot_oracle
                .get_last_checkpoint_before(data_type, window_start, pair_settings.aggregation_mode);

            let window_checkpoints: u64 = latest_checkpoint_index - window_start_index;
            if window_checkpoints.is_zero() {
                self
                    .emit(
                        TwapWindowEmpty {
                            pair_id: pair_settings.pair_id,
                            aggregation_mode: pair_settings.aggregation_mode,
                            latest_checkpoint_index,
                        },
                    );

                return (Zero::zero(), false, 0);
            }

            if window_checkpoints > max_window_checkpoints {
                self
                    .emit(
                        TwapWindowCheckpointsExceeded {
                            pair_id: pair_settings.pair_id,
                            aggregation_mode: pair_settings.aggregation_mode,
                            window_start_index,
                            latest_checkpoint_index,
                            max_window_checkpoints,
                        },
                    );

                return (Zero::zero(), false, 0);
            }

            let (pragma_twap, decimals): (u128, u32) = twap_oracle
                .calculate_twap(data_type, pair_settings.aggregation_mode, PRAGMA_TWAP_DURATION, window_start);
            // A TWAP whose magnitude no Wad may hold reads as zero, which the caller already
            // treats as a reading without a usable TWAP
            let twap: Wad = checked_pragma_price_to_wad(pragma_twap, decimals).unwrap_or(Zero::zero());

            let next_checkpoint: Checkpoint = spot_oracle
                .get_checkpoint(data_type, window_start_index + 1, pair_settings.aggregation_mode);
            let valid_until: u64 = next_checkpoint.timestamp + PRAGMA_TWAP_DURATION;

            self.twap_readings.write(pair, TwapReading { twap, latest_checkpoint_index, valid_until });

            (twap, true, window_checkpoints)
        }
    }

    fn is_current_reading(reading: TwapReading, latest_checkpoint_index: u64, block_timestamp: u64) -> bool {
        reading.latest_checkpoint_index == latest_checkpoint_index && block_timestamp < reading.valid_until
    }

    // The position of `pair_settings` among the batch's distinct pairs, appended if new. A pair is
    // its ID and aggregation mode together, as Pragma's `get_data` answers by both
    fn distinct_pair_index(ref distinct_pairs: Array<PairSettings>, pair_settings: PairSettings) -> u32 {
        let mut index: u32 = 0;
        for distinct_pair in distinct_pairs.span() {
            if *distinct_pair == pair_settings {
                break;
            }
            index += 1;
        }
        if index == distinct_pairs.len() {
            distinct_pairs.append(pair_settings);
        }

        index
    }

    // The spot readings of `distinct_pairs`, in their order: the median pairs' from one
    // `get_data_median_multi` call, which aggregates each pair's own sources as `get_data` does, and
    // every other pair's from its own `get_data` call. Unlike `get_data`, which prices a pair on Pragma's
    // conversion list by conversion in any mode, the batched call reads such a pair as zero. A pair Pragma
    // prices by conversion is therefore configured under the conversion-rate mode: under the median,
    // `set_pair_settings` rejects it at its TWAP probe, since Pragma keeps no median checkpoints for it.
    // Only a pair Pragma moves to conversion pricing after configuration reads as invalid here, and it
    // prices from its Ekubo leg with the upside frozen
    fn read_spot_responses(
        spot_oracle: IPragmaSpotOracleDispatcher, distinct_pairs: Span<PairSettings>,
    ) -> Span<PragmaPricesResponse> {
        let mut median_data_types: Array<DataType> = Default::default();
        for pair_settings in distinct_pairs {
            if *pair_settings.aggregation_mode == AggregationMode::Median {
                median_data_types.append(DataType::SpotEntry(*pair_settings.pair_id));
            }
        }
        let mut median_responses: Span<PragmaPricesResponse> = if median_data_types.is_empty() {
            array![].span()
        } else {
            // An empty source list uses each pair's own sources
            spot_oracle.get_data_median_multi(median_data_types.span(), array![].span())
        };

        let mut responses: Array<PragmaPricesResponse> = Default::default();
        for pair_settings in distinct_pairs {
            let response: PragmaPricesResponse = if *pair_settings.aggregation_mode == AggregationMode::Median {
                *median_responses.pop_front().unwrap()
            } else {
                read_spot_response(spot_oracle, *pair_settings)
            };
            responses.append(response);
        }

        responses.span()
    }

    // One pair's spot reading from its own `get_data` call. In the conversion-rate mode Pragma's read calls the
    // vault of the liquid staking token, and reverts when that call does, when the price it derives from the
    // vault's rate is zero ('Price conversion failed') or when the vault is unregistered ('No pool address for
    // given token'), so the read rides the raw call instead of the dispatcher, which propagates a revert. A
    // failed read answers as Pragma does for a pair it does not serve, all zero: it is invalid, so the asset
    // prices from its Ekubo leg with the upside frozen instead of the failure aborting the update for every yang
    fn read_spot_response(
        spot_oracle: IPragmaSpotOracleDispatcher, pair_settings: PairSettings,
    ) -> PragmaPricesResponse {
        let mut calldata: Array<felt252> = Default::default();
        DataType::SpotEntry(pair_settings.pair_id).serialize(ref calldata);
        pair_settings.aggregation_mode.serialize(ref calldata);

        let reading: SyscallResult<Span<felt252>> = call_contract_syscall(
            spot_oracle.contract_address, selector!("get_data"), calldata.span(),
        );

        match reading {
            Result::Ok(mut returndata) => Serde::deserialize(ref returndata),
            Result::Err(_) => Option::None,
        }.unwrap_or_default()
    }

    fn is_valid_price_update(
        update: PragmaPricesResponse, required: PriceValidityThresholds, block_timestamp: u64,
    ) -> bool {
        // check if the update is from enough sources
        let has_enough_sources: bool = required.sources <= update.num_sources_aggregated;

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
        let last_updated_timestamp: u64 = update.last_updated_timestamp;

        if block_timestamp <= last_updated_timestamp {
            return has_enough_sources;
        }

        // the result of `block_timestamp - last_updated_timestamp` can
        // never be negative if the code reaches here
        let is_fresh: bool = (block_timestamp - last_updated_timestamp) <= required.freshness;

        has_enough_sources && is_fresh
    }
}
