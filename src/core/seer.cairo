#[starknet::contract]
pub mod seer {
    use access_control::access_control_component;
    use core::num::traits::Zero;
    use opus::core::roles::seer_roles;
    use opus::core::shrine::shrine::SUSPENSION_GRACE_PERIOD;
    use opus::external::ekubo::{IEkuboOracleDispatcher, IEkuboOracleDispatcherTrait};
    use opus::external::interfaces::ITask;
    use opus::external::native_adapter::{INativeAdapterDispatcher, INativeAdapterDispatcherTrait};
    use opus::interfaces::IClassAdapter::{IClassAdapterDispatcher, IClassAdapterDispatcherTrait};
    use opus::interfaces::IERC20::{IERC20Dispatcher, IERC20DispatcherTrait};
    use opus::interfaces::IGate::{IGateDispatcher, IGateDispatcherTrait};
    use opus::interfaces::ISeer::ISeer;
    use opus::interfaces::ISentinel::{ISentinelDispatcher, ISentinelDispatcherTrait};
    use opus::interfaces::IShrine::{IShrineDispatcher, IShrineDispatcherTrait};
    use opus::types::{
        BoundDirective, ClassAdapterPrice, ConsecutiveClamps, GuardParams, YangAdapterClass, YangConfig,
        YangSuspensionStatus,
    };
    use opus::utils::math::{checked_scale_wad_by_ratio, pow10, saturating_scale_wad_by_ratio, scale_wad_by_ratio};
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
        // Each yang's class, the cached scaling inputs of its Sentinel entry, the cached reading of
        // its suspension, and the gate's asset amount per yang at its last stored price
        yang_configs: Map<ContractAddress, YangConfig>,
        // Exactly one adapter per class; both accessors reject `None`, and the constructor sets
        // both classes, so a read never sees an unset entry.
        // Any fallback occurs within the class adapter itself.
        class_adapters: Map<YangAdapterClass, IClassAdapterDispatcher>,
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
        UpdatePricesDone: UpdatePricesDone,
        YangAdapterClassSet: YangAdapterClassSet,
        YangNotConfigured: YangNotConfigured,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct ClassAdapterSet {
        #[key]
        pub class: YangAdapterClass,
        pub adapter: ContractAddress,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct PriceUpdate {
        pub adapter: ContractAddress,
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
    pub struct UpdatePricesDone {}

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct YangAdapterClassSet {
        #[key]
        pub yang: ContractAddress,
        pub class: YangAdapterClass,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct YangNotConfigured {
        #[key]
        pub yang: ContractAddress,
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
        independent_guard_params: GuardParams,
        native_guard_params: GuardParams,
    ) {
        self.access_control.initializer(admin, Option::Some(seer_roles::ADMIN));
        assert(shrine.is_non_zero(), 'SEER: Zero address');
        assert(sentinel.is_non_zero(), 'SEER: Zero address');

        self.shrine.write(IShrineDispatcher { contract_address: shrine });
        self.sentinel.write(ISentinelDispatcher { contract_address: sentinel });
        self.set_class_adapter_internal(YangAdapterClass::Independent, independent_adapter);
        self.set_class_adapter_internal(YangAdapterClass::Native, native_adapter);

        self.price_guard.set_params(YangAdapterClass::Independent, independent_guard_params);
        self.price_guard.set_params(YangAdapterClass::Native, native_guard_params);
    }

    //
    // External
    //

    #[abi(embed_v0)]
    impl ISeerImpl of ISeer<ContractState> {
        fn get_class_adapter(self: @ContractState, class: YangAdapterClass) -> ContractAddress {
            assert(class != YangAdapterClass::None, 'SEER: Invalid class');

            self.class_adapters.read(class).contract_address
        }

        fn get_yang_adapter_class(self: @ContractState, yang: ContractAddress) -> YangAdapterClass {
            self.yang_configs.read(yang).class
        }

        fn set_class_adapter(ref self: ContractState, class: YangAdapterClass, adapter: ContractAddress) {
            self.access_control.assert_has_role(seer_roles::SET_CLASS_ADAPTER);

            self.set_class_adapter_internal(class, adapter);
        }

        fn set_yang_adapter_class(ref self: ContractState, yang: ContractAddress, class: YangAdapterClass) {
            self.access_control.assert_has_role(seer_roles::SET_YANG_ADAPTER_CLASS);

            // Classing caches the gate holding the yang's assets and the decimals of its token, so
            // price updates call the gate directly and scale to wad without a `decimals()` call;
            // both are fixed once the yang is in the Sentinel. `None` stops pricing the yang
            let (gate, asset_decimals): (ContractAddress, u8) = if class == YangAdapterClass::None {
                (Zero::zero(), 0)
            } else {
                let gate: ContractAddress = self.sentinel.read().get_gate_address(yang);
                assert(gate.is_non_zero(), 'SEER: Yang not in Sentinel');

                // at most 18 for any yang the Sentinel admits
                (gate, IERC20Dispatcher { contract_address: yang }.decimals())
            };

            // Classing starts the yang's pricing afresh: the asset amount per yang of its last
            // stored price is dropped, so its next price is guarded whole. This is also how the
            // Seer is brought back in step after a price that it did not store itself. The guard's
            // clamp streak is not dropped with it: it is kept across a change of class
            // (`price_guard_component::bound_from`)
            let config: YangConfig = self.yang_configs.read(yang);
            self
                .yang_configs
                .write(
                    yang, YangConfig { class, asset_decimals, gate, last_asset_amt_per_yang: Zero::zero(), ..config },
                );

            self.emit(YangAdapterClassSet { yang, class });
        }

        fn update_prices(ref self: ContractState) {
            self.access_control.assert_has_role(seer_roles::UPDATE_PRICES);

            // The Purger holds this role to update the prices right after a redistribution, and a
            // call through this entry point is taken as that update
            let manually_rebase: bool = true;
            let yangs: Span<ContractAddress> = self.sentinel.read().get_yang_addresses();
            self.update_prices_internal(yangs, manually_rebase);
        }

        // Prices `yangs` alone, as `execute_task` prices every yang.
        // Fallback in case the next update after an outage hits the gas limit due to the interval walk.
        // The entry point is role-gated because a subset lets its sender choose which moves reach the Shrine:
        // a fall applied while a trove's other collateral keeps a stale price can make the trove liquidatable
        // in the same transaction, and a rise applied while a fallen yang keeps its stale price lets it borrow
        // against that price. A yang without a class, an address that is no yang included, is skipped with
        // `YangNotConfigured`, and a yang listed twice is priced twice in the interval, which the guard holds
        // and `Exempt` re-advances, as two updates do
        fn update_yang_prices(ref self: ContractState, yangs: Span<ContractAddress>) {
            self.access_control.assert_has_role(seer_roles::UPDATE_YANG_PRICES);

            let manually_rebase: bool = false;
            self.update_prices_internal(yangs, manually_rebase);
        }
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
            self.access_control.assert_has_role(seer_roles::SET_GUARD_PARAMS);

            self.price_guard.set_params(class, params);
        }
    }

    #[abi(embed_v0)]
    impl ITaskImpl of ITask<ContractState> {
        // An update can run at any time, so keepers set their own cadence
        fn probe_task(self: @ContractState) -> bool {
            true
        }

        fn execute_task(ref self: ContractState) {
            // Anyone can update at any time: the guard holds one price per interval, so a minimum
            // spacing between updates would only let one update lock out the next, including a
            // keeper's answer to a forced reference read
            let manually_rebase: bool = false;
            let yangs: Span<ContractAddress> = self.sentinel.read().get_yang_addresses();
            self.update_prices_internal(yangs, manually_rebase);
        }
    }

    //
    // Internal
    //

    #[generate_trait]
    impl SeerInternalFunctions of SeerInternalFunctionsTrait {
        fn set_class_adapter_internal(ref self: ContractState, class: YangAdapterClass, adapter: ContractAddress) {
            assert(adapter.is_non_zero(), 'SEER: Zero address');
            assert(class != YangAdapterClass::None, 'SEER: Invalid class');

            // The Native adapter's Ekubo oracle is resolved at configuration rather than per update, so an
            // address that cannot report one reverts here instead of in every later update
            if class == YangAdapterClass::Native {
                let native_adapter: INativeAdapterDispatcher = INativeAdapterDispatcher { contract_address: adapter };
                let ekubo_oracle: ContractAddress = native_adapter.get_ekubo_oracle();
                self.ekubo_oracle.write(IEkuboOracleDispatcher { contract_address: ekubo_oracle });
            }

            self.class_adapters.write(class, IClassAdapterDispatcher { contract_address: adapter });

            self.emit(ClassAdapterSet { class, adapter });
        }

        fn update_prices_internal(ref self: ContractState, yangs: Span<ContractAddress>, manually_rebase: bool) {
            let shrine: IShrineDispatcher = self.shrine.read();
            let now: u64 = get_block_timestamp();

            // First pass: resolve each yang's class, gathering the yangs of each class into one
            // batch. A permanently suspended yang is skipped, and a yang without a class emits
            // `YangNotConfigured` and is skipped
            let mut classed_yangs: Array<(ContractAddress, YangConfig)> = Default::default();
            let mut independent_yangs: Array<ContractAddress> = Default::default();
            let mut native_yangs: Array<ContractAddress> = Default::default();
            for yang in yangs {
                let yang: ContractAddress = *yang;
                let config: YangConfig = self.yang_configs.read(yang);
                if config.delisted {
                    continue;
                }

                // A yang without a class is not priced, so its suspension is not read: an address that is no
                // yang, which `update_yang_prices` accepts, has no class and is skipped before the Shrine is
                // asked about it
                if config.class == YangAdapterClass::None {
                    self.emit(YangNotConfigured { yang });
                    continue;
                }

                // The Shrine suspends only an unsuspended yang and makes a suspension permanent a
                // fixed grace period later, so a yang read unsuspended cannot be permanently
                // suspended until that period has passed: its status is re-read only from then. A
                // temporary suspension is re-read at every update, and a permanent one is final
                let config: YangConfig = if now >= config.next_suspension_check {
                    match shrine.get_yang_suspension_status(yang) {
                        YangSuspensionStatus::None => {
                            let next_suspension_check: u64 = now + SUSPENSION_GRACE_PERIOD;
                            let config: YangConfig = YangConfig { next_suspension_check, ..config };
                            self.yang_configs.write(yang, config);

                            config
                        },
                        YangSuspensionStatus::Temporary => config,
                        YangSuspensionStatus::Permanent => {
                            self.yang_configs.write(yang, YangConfig { delisted: true, ..config });
                            continue;
                        },
                    }
                } else {
                    config
                };

                match config.class {
                    YangAdapterClass::None => { continue; },
                    YangAdapterClass::Independent => { independent_yangs.append(yang); },
                    YangAdapterClass::Native => { native_yangs.append(yang); },
                }
                classed_yangs.append((yang, config));
            }

            // One call per class adapter for all of its assets
            let independent_adapter: IClassAdapterDispatcher = self.class_adapters.read(YangAdapterClass::Independent);
            let native_adapter: IClassAdapterDispatcher = self.class_adapters.read(YangAdapterClass::Native);

            let mut independent_results: Span<Result<ClassAdapterPrice, felt252>> = fetch_batch(
                independent_adapter, independent_yangs.span(),
            );
            let mut native_results: Span<Result<ClassAdapterPrice, felt252>> = fetch_batch(
                native_adapter, native_yangs.span(),
            );

            // The batches share the oracle token's median prices through the cache of the Ekubo oracle that the Native
            // adapter quotes through; clearing it once they are done confines the cache to this update
            self.ekubo_oracle.read().clear_oracle_token_prices();

            // Second pass, in the Sentinel's yang order: scale each yang's result, guard the
            // candidate, then call shrine.advance(). Any per-yang fetch failure, and a candidate
            // past the Wad ceiling, emits `PriceUpdateMissed` and moves on, so one broken feed
            // cannot block the rest (adapters return Err instead of panicking).
            //
            // Repeat updates within an interval are allowed: the price guard holds the
            // already-stored price for guarded directives (interval idempotence — no cap
            // stacking) except that a `DownAccelerated` update replaces a price bounded under
            // `UpFrozen`, while the Exempt path re-advances.
            //
            // A redistribution rebases a gate: the Shrine takes the redistributed yang out of its
            // total while the assets stay in the gate, so each remaining yang converts to more
            // assets, and the troves that received the redistributed debt are valued without that
            // collateral until the yang's price carries it. The Purger holds the `UPDATE_PRICES`
            // role to update the prices right after a redistribution for this reason, so in an
            // update through `update_prices` a rise of a yang's asset amount since the yang's last
            // stored price is the rebase, and it reaches the stored price in full under every
            // directive: the guard bounds the asset's price at the amount of the last stored
            // price, and the Seer scales the guard's result by the rebase. A `DownAccelerated`
            // update that later replaces a frozen price keeps the rebase too, as the guard bounds
            // it at the frozen price's scale. In `execute_task` a rise — a donation to the gate —
            // stays inside the guarded candidate, and so does the rebase of a yang whose price the
            // Purger's update missed. A donation made between a yang's last stored price and a call
            // to `update_prices` counts as the yang's rebase.
            for classed_yang in classed_yangs {
                let (yang, config): (ContractAddress, YangConfig) = classed_yang;
                let is_native: bool = config.class == YangAdapterClass::Native;
                let (adapter, result): (ContractAddress, Result<ClassAdapterPrice, felt252>) = if is_native {
                    (native_adapter.contract_address, *native_results.pop_front().unwrap())
                } else {
                    (independent_adapter.contract_address, *independent_results.pop_front().unwrap())
                };

                match result {
                    Result::Ok(ClassAdapterPrice {
                        price: asset_price, twap: asset_twap, directive,
                    }) => {
                        let asset_amt_per_yang: Wad = asset_amt_per_yang(config);
                        // A price held just under `MAX_USABLE_PRICE` times the amount per yang of a gate that
                        // holds only the Sentinel's seed deposit and a donation of a fraction of a token passes
                        // the Wad ceiling
                        let candidate: Wad =
                            match checked_scale_wad_by_ratio(asset_price, asset_amt_per_yang, WAD_ONE.into()) {
                            Option::Some(candidate) => candidate,
                            Option::None => {
                                self.emit(PriceUpdateMissed { yang });
                                continue;
                            },
                        };

                        let price: Wad = if directive == BoundDirective::Exempt {
                            // agreeing independent sources: accept uncapped and
                            // clear the consecutive-clamp counters
                            self.price_guard.reset_consecutive_clamps(yang);

                            candidate
                        } else if manually_rebase && config.last_asset_amt_per_yang.is_non_zero() {
                            // No amount is stored from the yang's classing until its next price, which
                            // is guarded whole. The amount per yang never falls, so this is at most the candidate
                            let candidate_before_rebase: Wad = asset_price * config.last_asset_amt_per_yang;
                            // Saturating: a TWAP far above the candidate, from a pool held high for the
                            // TWAP's window, times a large amount per yang can pass the Wad ceiling where the
                            // candidate does not, and the guard compares it only with a lower bound
                            let twap_candidate_before_rebase: Wad = saturating_scale_wad_by_ratio(
                                asset_twap, config.last_asset_amt_per_yang, WAD_ONE.into(),
                            );
                            let bounded: Wad = self
                                .price_guard
                                .bound(
                                    shrine,
                                    yang,
                                    candidate_before_rebase,
                                    twap_candidate_before_rebase,
                                    directive,
                                    config.class,
                                    now,
                                );

                            // In 256 bits: a donation to a gate that holds little more than the Sentinel's
                            // deposit can make one yang convert to so many assets that the bounded price
                            // times the amount passes the Wad ceiling, although the scaled price does not:
                            // it is at most the candidate, or the stored price carried by the rebase where
                            // the guard holds or clamps a fall
                            scale_wad_by_ratio(bounded, asset_amt_per_yang, config.last_asset_amt_per_yang)
                        } else {
                            let twap_candidate: Wad = saturating_scale_wad_by_ratio(
                                asset_twap, asset_amt_per_yang, WAD_ONE.into(),
                            );

                            self
                                .price_guard
                                .bound(shrine, yang, candidate, twap_candidate, directive, config.class, now)
                        };

                        shrine.advance(yang, price);

                        // The stored amount is in memory, so the yang's slots are written only when
                        // the amount has moved
                        if asset_amt_per_yang != config.last_asset_amt_per_yang {
                            self
                                .yang_configs
                                .write(yang, YangConfig { last_asset_amt_per_yang: asset_amt_per_yang, ..config });
                        }

                        self.emit(PriceUpdate { adapter, yang, price, candidate, directive });
                    },
                    Result::Err(_) => { self.emit(PriceUpdateMissed { yang }); },
                }
            }

            self.emit(UpdatePricesDone {});
        }
    }

    // A class adapter's results for `assets`, skipping the call when the class has none
    fn fetch_batch(
        adapter: IClassAdapterDispatcher, assets: Span<ContractAddress>,
    ) -> Span<Result<ClassAdapterPrice, felt252>> {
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

        (asset_amt * pow10(WAD_DECIMALS - config.asset_decimals)).into()
    }
}
