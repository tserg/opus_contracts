#[starknet::contract]
pub mod seer {
    use access_control::access_control_component;
    use core::num::traits::{Bounded, Pow, Zero};
    use opus::core::roles::seer_roles;
    use opus::core::shrine::shrine::SUSPENSION_GRACE_PERIOD;
    use opus::external::ekubo::{IEkuboOracleDispatcher, IEkuboOracleDispatcherTrait};
    use opus::external::interfaces::ITask;
    use opus::external::native_oracle::{INativeOracleDispatcher, INativeOracleDispatcherTrait};
    use opus::interfaces::IClassOracle::{IClassOracleDispatcher, IClassOracleDispatcherTrait};
    use opus::interfaces::IERC20::{IERC20Dispatcher, IERC20DispatcherTrait};
    use opus::interfaces::IERC4626::{IERC4626Dispatcher, IERC4626DispatcherTrait};
    use opus::interfaces::IGate::{IGateDispatcher, IGateDispatcherTrait};
    use opus::interfaces::ISeer::ISeer;
    use opus::interfaces::ISentinel::{ISentinelDispatcher, ISentinelDispatcherTrait};
    use opus::interfaces::IShrine::{IShrineDispatcher, IShrineDispatcherTrait};
    use opus::types::{
        BoundDirective, ConsecutiveClamps, GuardParams, PriceType, YangConfig, YangOracleClass, YangSuspensionStatus,
    };
    use opus::utils::price_guard::{IPriceGuard, price_guard_component};
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess, StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_block_timestamp};
    use wadray::{WAD_DECIMALS, WAD_ONE, Wad};

    //
    // Components
    //

    component!(path: access_control_component, storage: access_control, event: AccessControlEvent);

    #[abi(embed_v0)]
    impl AccessControlPublic = access_control_component::AccessControl<ContractState>;
    impl AccessControlHelpers = access_control_component::AccessControlHelpers<ContractState>;

    component!(path: price_guard_component, storage: price_guard, event: PriceGuardEvent);

    impl PriceGuardHelpers = price_guard_component::PriceGuardHelpers<ContractState>;

    //
    // Constants
    //

    pub const UPDATE_FREQUENCY_LOWER_BOUND: u64 = 15; // seconds (approx. Starknet block prod goal)
    pub const UPDATE_FREQUENCY_UPPER_BOUND: u64 = 4 * 60 * 60; // 4 hours * 60 minutes * 60 seconds

    //
    // Storage
    //

    #[storage]
    struct Storage {
        #[substorage(v0)]
        access_control: access_control_component::Storage,
        #[substorage(v0)]
        price_guard: price_guard_component::Storage,
        // Shrine associated with this module
        // this is where a valid price update is posted to
        shrine: IShrineDispatcher,
        // Sentinel associated with the Shrine and this module
        sentinel: ISentinelDispatcher,
        // Each yang's class, price type and the cached scaling inputs of its Sentinel entry
        yang_configs: Map<ContractAddress, YangConfig>,
        // The underlying asset of a Vault yang, read only for Vault yangs
        vault_assets: Map<ContractAddress, ContractAddress>,
        // Exactly one adapter per class; both accessors reject `None`, and the constructor sets
        // both classes, so a read never sees an unset entry.
        // Any fallback occurs within the class adapter itself.
        class_adapters: Map<YangOracleClass, IClassOracleDispatcher>,
        // Block timestamp of the last `update_prices_internal` execution
        last_update_prices_call_timestamp: u64,
        // The minimal time difference in seconds of how often we
        // want to fetch from the oracle.
        update_frequency: u64,
        // The Ekubo oracle the Native adapter quotes through, read from the adapter when it is
        // set: an adapter fixes its Ekubo oracle at construction, so only a swap changes it
        ekubo_oracle: IEkuboOracleDispatcher,
    }

    //
    // Events
    //

    #[event]
    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub enum Event {
        AccessControlEvent: access_control_component::Event,
        PriceGuardEvent: price_guard_component::Event,
        ClassAdapterSet: ClassAdapterSet,
        PriceUpdate: PriceUpdate,
        PriceUpdateMissed: PriceUpdateMissed,
        UpdateFrequencyUpdated: UpdateFrequencyUpdated,
        UpdatePricesDone: UpdatePricesDone,
        YangNotConfigured: YangNotConfigured,
        YangOracleClassSet: YangOracleClassSet,
        YangPriceTypeUpdated: YangPriceTypeUpdated,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct ClassAdapterSet {
        #[key]
        pub class: YangOracleClass,
        pub adapter: ContractAddress,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct PriceUpdate {
        pub oracle: ContractAddress,
        #[key]
        pub yang: ContractAddress,
        pub price: Wad,
        pub candidate: Wad,
        pub directive: BoundDirective,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct PriceUpdateMissed {
        #[key]
        pub yang: ContractAddress,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct UpdateFrequencyUpdated {
        pub old_frequency: u64,
        pub new_frequency: u64,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct UpdatePricesDone {}

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct YangNotConfigured {
        #[key]
        pub yang: ContractAddress,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct YangOracleClassSet {
        #[key]
        pub yang: ContractAddress,
        pub class: YangOracleClass,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct YangPriceTypeUpdated {
        #[key]
        pub yang: ContractAddress,
        pub price_type: PriceType,
    }

    //
    // Constructor
    //

    #[constructor]
    fn constructor(
        ref self: ContractState,
        admin: ContractAddress,
        shrine: ContractAddress,
        sentinel: ContractAddress,
        independent_adapter: ContractAddress,
        native_adapter: ContractAddress,
        update_frequency: u64,
        independent_guard_params: GuardParams,
        native_guard_params: GuardParams,
    ) {
        self.access_control.initializer(admin, Option::Some(seer_roles::ADMIN));
        assert(shrine.is_non_zero(), 'SEER: Zero address');
        assert(sentinel.is_non_zero(), 'SEER: Zero address');

        self.shrine.write(IShrineDispatcher { contract_address: shrine });
        self.sentinel.write(ISentinelDispatcher { contract_address: sentinel });
        self.set_class_adapter_internal(YangOracleClass::Independent, independent_adapter);
        self.set_class_adapter_internal(YangOracleClass::Native, native_adapter);

        self.set_update_frequency_internal(update_frequency);

        self.price_guard.set_params(YangOracleClass::Independent, independent_guard_params);
        self.price_guard.set_params(YangOracleClass::Native, native_guard_params);
    }

    //
    // External
    //

    #[abi(embed_v0)]
    impl ISeerImpl of ISeer<ContractState> {
        fn get_class_adapter(self: @ContractState, class: YangOracleClass) -> ContractAddress {
            assert(class != YangOracleClass::None, 'SEER: Invalid class');

            self.class_adapters.read(class).contract_address
        }

        fn get_yang_oracle_class(self: @ContractState, yang: ContractAddress) -> YangOracleClass {
            self.yang_configs.read(yang).class
        }

        fn get_update_frequency(self: @ContractState) -> u64 {
            self.update_frequency.read()
        }

        fn get_yang_price_type(self: @ContractState, yang: ContractAddress) -> PriceType {
            self.yang_configs.read(yang).price_type
        }

        fn set_class_adapter(ref self: ContractState, class: YangOracleClass, adapter: ContractAddress) {
            self.access_control.assert_has_role(seer_roles::SET_CLASS_ADAPTER);

            self.set_class_adapter_internal(class, adapter);
        }

        fn set_yang_oracle_class(ref self: ContractState, yang: ContractAddress, class: YangOracleClass) {
            self.access_control.assert_has_role(seer_roles::SET_YANG_ORACLE_CLASS);

            // Classing caches the gate holding the yang's assets and the scale of its decimals, so
            // price updates call the gate directly and scale to wad without a `decimals()` call;
            // both are fixed once the yang is in the Sentinel. `None` stops pricing the yang
            let (gate, asset_amt_scale): (ContractAddress, u128) = if class == YangOracleClass::None {
                (Zero::zero(), 0)
            } else {
                let gate: ContractAddress = self.sentinel.read().get_gate_address(yang);
                assert(gate.is_non_zero(), 'SEER: Yang not in Sentinel');

                // at most 18 for any yang the Sentinel admits
                let decimals: u8 = IERC20Dispatcher { contract_address: yang }.decimals();
                (gate, 10_u128.pow((WAD_DECIMALS - decimals).into()))
            };

            let config: YangConfig = self.yang_configs.read(yang);
            self.yang_configs.write(yang, YangConfig { class, asset_amt_scale, gate, ..config });

            self.emit(YangOracleClassSet { yang, class });
        }

        fn set_update_frequency(ref self: ContractState, new_frequency: u64) {
            self.access_control.assert_has_role(seer_roles::SET_UPDATE_FREQUENCY);

            self.set_update_frequency_internal(new_frequency);
        }

        fn set_yang_price_type(ref self: ContractState, yang: ContractAddress, price_type: PriceType) {
            self.access_control.assert_has_role(seer_roles::SET_YANG_PRICE_TYPE);

            let (conversion_rate_scale, asset): (u128, ContractAddress) = match price_type {
                PriceType::Direct => (0, Zero::zero()),
                PriceType::Vault => {
                    assert(
                        IERC20Dispatcher { contract_address: yang }.decimals() == WAD_DECIMALS, 'SEER: Not wad scale',
                    );

                    let vault = IERC4626Dispatcher { contract_address: yang };
                    // This will throw if the yang is not a vault
                    let asset: ContractAddress = vault.asset();
                    let conversion_rate: u256 = vault.convert_to_assets(WAD_ONE.into());
                    assert(conversion_rate.is_non_zero(), 'SEER: Zero conversion rate');

                    let asset_decimals: u8 = IERC20Dispatcher { contract_address: asset }.decimals();
                    assert(asset_decimals <= WAD_DECIMALS, 'SEER: Too many decimals');

                    (10_u128.pow((WAD_DECIMALS - asset_decimals).into()), asset)
                },
            };

            let config: YangConfig = self.yang_configs.read(yang);
            self.yang_configs.write(yang, YangConfig { price_type, conversion_rate_scale, ..config });
            self.vault_assets.write(yang, asset);

            self.emit(YangPriceTypeUpdated { yang, price_type });
        }

        fn update_prices(ref self: ContractState) {
            self.access_control.assert_has_role(seer_roles::UPDATE_PRICES);

            self.update_prices_internal();
        }
    }

    #[abi(embed_v0)]
    impl IPriceGuardImpl of IPriceGuard<ContractState> {
        fn get_guard_params(self: @ContractState, class: YangOracleClass) -> GuardParams {
            self.price_guard.get_params(class)
        }

        fn get_consecutive_clamps(self: @ContractState, yang: ContractAddress) -> ConsecutiveClamps {
            self.price_guard.get_consecutive_clamps(yang)
        }

        fn set_guard_params(ref self: ContractState, class: YangOracleClass, params: GuardParams) {
            self.access_control.assert_has_role(seer_roles::SET_GUARD_PARAMS);

            self.price_guard.set_params(class, params);
        }
    }

    #[abi(embed_v0)]
    impl ITaskImpl of ITask<ContractState> {
        fn probe_task(self: @ContractState) -> bool {
            let seconds_since_last_update: u64 = get_block_timestamp() - self.last_update_prices_call_timestamp.read();
            self.update_frequency.read() <= seconds_since_last_update
        }

        fn execute_task(ref self: ContractState) {
            assert(self.probe_task(), 'SEER: Too soon to update prices');
            self.update_prices_internal();
        }
    }

    //
    // Internal
    //

    #[generate_trait]
    impl SeerInternalFunctions of SeerInternalFunctionsTrait {
        fn set_update_frequency_internal(ref self: ContractState, new_frequency: u64) {
            assert(
                UPDATE_FREQUENCY_LOWER_BOUND <= new_frequency && new_frequency <= UPDATE_FREQUENCY_UPPER_BOUND,
                'SEER: Frequency out of bounds',
            );

            let old_frequency: u64 = self.update_frequency.read();
            self.update_frequency.write(new_frequency);

            self.emit(UpdateFrequencyUpdated { old_frequency, new_frequency });
        }

        fn set_class_adapter_internal(ref self: ContractState, class: YangOracleClass, adapter: ContractAddress) {
            assert(adapter.is_non_zero(), 'SEER: Zero address');
            assert(class != YangOracleClass::None, 'SEER: Invalid class');

            // The Native adapter's Ekubo oracle is resolved at configuration rather than per update, so an
            // address that cannot report one reverts here instead of in every later update
            if class == YangOracleClass::Native {
                let native_adapter: INativeOracleDispatcher = INativeOracleDispatcher { contract_address: adapter };
                let ekubo_oracle: ContractAddress = native_adapter.get_ekubo_oracle();
                self.ekubo_oracle.write(IEkuboOracleDispatcher { contract_address: ekubo_oracle });
            }

            self.class_adapters.write(class, IClassOracleDispatcher { contract_address: adapter });

            self.emit(ClassAdapterSet { class, adapter });
        }

        fn update_prices_internal(ref self: ContractState) {
            let shrine: IShrineDispatcher = self.shrine.read();
            let sentinel: ISentinelDispatcher = self.sentinel.read();
            let now: u64 = get_block_timestamp();

            // First pass: resolve each yang's class and price-bearing asset, gathering the assets of
            // each class into one batch. A permanently suspended yang is skipped, and a yang
            // without a class emits `YangNotConfigured` and is skipped
            let mut classed_yangs: Array<(ContractAddress, YangConfig)> = Default::default();
            let mut independent_assets: Array<ContractAddress> = Default::default();
            let mut native_assets: Array<ContractAddress> = Default::default();
            for yang in sentinel.get_yang_addresses() {
                let yang: ContractAddress = *yang;
                let config: YangConfig = self.yang_configs.read(yang);
                if config.delisted {
                    continue;
                }

                // The Shrine suspends only an unsuspended yang and makes a suspension permanent a
                // fixed grace period later, so a yang read unsuspended cannot be permanently
                // suspended until that period has passed: its status is re-read only from then. A
                // temporary suspension is re-read at every update, and a permanent one is final
                if now >= config.next_suspension_check {
                    match shrine.get_yang_suspension_status(yang) {
                        YangSuspensionStatus::None => {
                            let next_suspension_check: u64 = now + SUSPENSION_GRACE_PERIOD;
                            self.yang_configs.write(yang, YangConfig { next_suspension_check, ..config });
                        },
                        YangSuspensionStatus::Temporary => {},
                        YangSuspensionStatus::Permanent => {
                            self.yang_configs.write(yang, YangConfig { delisted: true, ..config });
                            continue;
                        },
                    }
                }

                if config.class == YangOracleClass::None {
                    self.emit(YangNotConfigured { yang });
                    continue;
                }

                let asset: ContractAddress = match config.price_type {
                    PriceType::Direct => yang,
                    PriceType::Vault => self.vault_assets.read(yang),
                };

                if config.class == YangOracleClass::Native {
                    native_assets.append(asset);
                } else {
                    independent_assets.append(asset);
                }
                classed_yangs.append((yang, config));
            }

            // One call per class adapter for all of its assets
            let independent_adapter: IClassOracleDispatcher = self.class_adapters.read(YangOracleClass::Independent);
            let native_adapter: IClassOracleDispatcher = self.class_adapters.read(YangOracleClass::Native);

            let mut independent_results: Span<Result<(Wad, BoundDirective), felt252>> = fetch_batch(
                independent_adapter, independent_assets.span(),
            );
            let mut native_results: Span<Result<(Wad, BoundDirective), felt252>> = fetch_batch(
                native_adapter, native_assets.span(),
            );

            // The batches share the oracle token's median prices through the cache of the Ekubo oracle that the Native
            // adapter quotes through; clearing it once they are done confines the cache to this update
            self.ekubo_oracle.read().clear_oracle_token_prices();

            // Second pass, in the Sentinel's yang order: scale each yang's result, guard the
            // candidate, then call shrine.advance(). Any per-yang fetch/scaling failure emits
            // `PriceUpdateMissed` and moves on, so one broken feed cannot block the rest
            // (adapters return Err instead of panicking).
            //
            // Repeat updates within an interval are allowed: the price guard holds the
            // already-stored price for guarded directives (interval idempotence — no cap
            // stacking), while the Exempt path re-advances so same-interval repricings of
            // genuine state changes (e.g. the Purger's post-redistribution gate rebase,
            // which appreciates `asset_amt_per_yang`) take effect immediately.
            for classed_yang in classed_yangs {
                let (yang, config): (ContractAddress, YangConfig) = classed_yang;
                let is_native: bool = config.class == YangOracleClass::Native;
                let (adapter, result): (IClassOracleDispatcher, Result<(Wad, BoundDirective), felt252>) = if is_native {
                    (native_adapter, *native_results.pop_front().unwrap())
                } else {
                    (independent_adapter, *independent_results.pop_front().unwrap())
                };

                match result {
                    Result::Ok((
                        oracle_price, directive,
                    )) => {
                        let asset_price: Option<Wad> = match config.price_type {
                            PriceType::Direct => Option::Some(oracle_price),
                            PriceType::Vault => scale_vault_price(yang, config.conversion_rate_scale, oracle_price),
                        };

                        match asset_price {
                            Option::Some(asset_price) => {
                                let candidate: Wad = asset_price * asset_amt_per_yang(config);
                                let price: Wad = if directive == BoundDirective::Exempt {
                                    // agreeing independent sources: accept uncapped and
                                    // clear the consecutive-clamp counters
                                    self.price_guard.reset_consecutive_clamps(yang);

                                    candidate
                                } else {
                                    self.price_guard.bound(shrine, yang, candidate, directive, config.class, now)
                                };
                                shrine.advance(yang, price);

                                self
                                    .emit(
                                        PriceUpdate {
                                            oracle: adapter.contract_address, yang, price, candidate, directive,
                                        },
                                    );
                            },
                            Option::None => { self.emit(PriceUpdateMissed { yang }); },
                        }
                    },
                    Result::Err(_) => { self.emit(PriceUpdateMissed { yang }); },
                }
            }

            self.last_update_prices_call_timestamp.write(now);

            self.emit(UpdatePricesDone {});
        }
    }

    // A class adapter's results for `assets`, skipping the call when the class has none
    fn fetch_batch(
        adapter: IClassOracleDispatcher, assets: Span<ContractAddress>,
    ) -> Span<Result<(Wad, BoundDirective), felt252>> {
        if assets.is_empty() {
            array![].span()
        } else {
            adapter.fetch(assets)
        }
    }

    // The Gate's `get_asset_amt_per_yang`, without the Sentinel hop or the Gate's per-call
    // `decimals()`: the gate converts one wad of yang to assets by its own accounting, and the
    // Seer scales that amount to wad with the decimals cached when the yang was classed
    fn asset_amt_per_yang(config: YangConfig) -> Wad {
        let asset_amt: u128 = IGateDispatcher { contract_address: config.gate }.convert_to_assets(WAD_ONE.into());

        (asset_amt * config.asset_amt_scale).into()
    }

    // Vault-share scaling with value checks instead of a naked `convert_to_assets` unwrap:
    // a zero or overflow-bound conversion rate becomes a missed update instead of a revert
    // that would block every other yang in the loop.
    fn scale_vault_price(yang: ContractAddress, conversion_rate_scale: u128, oracle_price: Wad) -> Option<Wad> {
        let rate: u256 = IERC4626Dispatcher { contract_address: yang }.convert_to_assets(WAD_ONE.into());
        if rate.is_zero() {
            return Option::None;
        }
        let max_rate: u256 = (Bounded::<u128>::MAX / conversion_rate_scale).into();
        if rate > max_rate {
            return Option::None;
        }
        let scaled_rate: u128 = rate.try_into().unwrap() * conversion_rate_scale;
        Option::Some(oracle_price * scaled_rate.into())
    }
}
