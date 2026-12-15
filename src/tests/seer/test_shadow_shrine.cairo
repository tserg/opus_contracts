mod test_shadow_shrine {
    use opus::external::interfaces::{ITaskDispatcher, ITaskDispatcherTrait};
    use opus::external::roles::{independent_adapter_roles, native_adapter_roles};
    use opus::interfaces::ISeer::{ISeerDispatcher, ISeerDispatcherTrait};
    use opus::interfaces::ISentinel::ISentinelDispatcherTrait;
    use opus::interfaces::IShrine::IShrineDispatcherTrait;
    use opus::mock::shadow_shrine::{IShadowShrineDispatcher, IShadowShrineDispatcherTrait, shadow_shrine};
    use opus::tests::common;
    use opus::tests::seer::utils::seer_utils;
    use opus::tests::seer::utils::seer_utils::SeerTestConfig;
    use opus::types::YangAdapterClass;
    use snforge_std::{
        CheatSpan, ContractClassTrait, DeclareResultTrait, EventSpyAssertionsTrait, cheat_caller_address, declare,
        spy_events,
    };
    use starknet::get_block_timestamp;
    use wadray::{WAD_ONE, Wad};

    // A second Seer over the fixture's adapters and Sentinel, wired to a shadow of the fixture's Shrine. It holds no
    // role on the Shrine
    fn deploy_shadow_seer(cfg: SeerTestConfig) -> (IShadowShrineDispatcher, ISeerDispatcher) {
        let (shadow, _) = declare("shadow_shrine")
            .unwrap()
            .contract_class()
            .deploy(@array![cfg.shrine.contract_address.into()])
            .expect('shadow deploy failed');

        let mut calldata: Array<felt252> = array![
            common::SEER_ADMIN.into(),
            shadow.into(),
            cfg.sentinel.contract_address.into(),
            cfg.independent.into(),
            cfg.native.into(),
        ];
        seer_utils::std_independent_guard().serialize(ref calldata);
        seer_utils::std_native_guard().serialize(ref calldata);
        let (seer, _) = declare("seer").unwrap().contract_class().deploy(@calldata).expect('seer deploy failed');

        common::grant_role_for_address(cfg.independent, independent_adapter_roles::FETCH, seer);
        common::grant_role_for_address(cfg.native, native_adapter_roles::FETCH, seer);

        let seer = ISeerDispatcher { contract_address: seer };
        seer_utils::classify_independent(seer, array![cfg.eth, cfg.wbtc].span());
        cheat_caller_address(seer.contract_address, common::SEER_ADMIN, CheatSpan::TargetCalls(1));
        seer.set_yang_adapter_class(cfg.lords, YangAdapterClass::Native);

        (IShadowShrineDispatcher { contract_address: shadow }, seer)
    }

    // The shadow Seer's update reports the price it would store and leaves the Shrine as it was
    #[test]
    fn test_shadow_update_reports_price_without_storing() {
        let cfg = seer_utils::deploy_full();
        let (shadow, shadow_seer) = deploy_shadow_seer(cfg);
        assert_eq!(shadow.get_shrine(), cfg.shrine.contract_address, "wrong shrine");

        let (shrine_price, shrine_cumulative, shrine_interval) = cfg.shrine.get_current_yang_price(cfg.eth);
        assert_eq!(
            shadow.get_current_yang_price(cfg.eth),
            (shrine_price, shrine_cumulative, shrine_interval),
            "read not forwarded",
        );

        common::advance_intervals(1);
        let market: Wad = (seer_utils::ETH_INIT_PRICE + WAD_ONE).into();
        seer_utils::refresh_independent(cfg, cfg.eth, market);
        seer_utils::refresh_independent(cfg, cfg.wbtc, seer_utils::WBTC_INIT_PRICE.into());

        let mut spy = spy_events();
        ITaskDispatcher { contract_address: shadow_seer.contract_address }.execute_task();

        assert_eq!(
            cfg.shrine.get_current_yang_price(cfg.eth),
            (shrine_price, shrine_cumulative, shrine_interval),
            "shadow update wrote to the Shrine",
        );
        spy
            .assert_emitted(
                @array![
                    (
                        shadow.contract_address,
                        shadow_shrine::Event::ShadowYangPriceUpdated(
                            shadow_shrine::ShadowYangPriceUpdated {
                                caller: shadow_seer.contract_address,
                                yang: cfg.eth,
                                price: market * cfg.sentinel.get_asset_amt_per_yang(cfg.eth),
                                interval: get_block_timestamp() / 1800,
                                shrine_price,
                                shrine_interval,
                            },
                        ),
                    ),
                ],
            );
    }
}
