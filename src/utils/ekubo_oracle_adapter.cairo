use opus::types::QuoteTokenInfo;
use starknet::ContractAddress;

#[starknet::interface]
pub trait IEkuboOracleAdapter<TContractState> {
    // getters
    fn get_ekubo_core(self: @TContractState) -> ContractAddress;
    fn get_oracle_extension(self: @TContractState) -> ContractAddress;
    fn get_quote_tokens(self: @TContractState) -> Span<QuoteTokenInfo>;
    fn get_twap_duration(self: @TContractState) -> u64;
    // setters
    fn set_oracle_extension(ref self: TContractState, oracle_extension: ContractAddress);
    fn set_quote_tokens(ref self: TContractState, quote_tokens: Span<ContractAddress>);
    fn set_twap_duration(ref self: TContractState, twap_duration: u64);
}

#[starknet::component]
pub mod ekubo_oracle_adapter_component {
    use core::integer::u512;
    use core::num::traits::{Bounded, WideMul, Zero};
    use opus::external::interfaces::{
        IEkuboCoreDispatcher, IEkuboCoreDispatcherTrait, IEkuboOracleExtensionDispatcher,
        IEkuboOracleExtensionDispatcherTrait,
    };
    use opus::interfaces::IERC20::{IERC20Dispatcher, IERC20DispatcherTrait};
    use opus::types::ekubo::PoolKey;
    use opus::types::{AssetInfo, MedianOracleTokenPrice, QuoteTokenInfo};
    use opus::utils::math::{checked_convert_ekubo_oracle_price_to_wad, median_of_three};
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess, StoragePointerWriteAccess,
    };
    use starknet::syscalls::call_contract_syscall;
    use starknet::{ContractAddress, SyscallResult, get_block_timestamp, get_caller_address};
    use wadray::{WAD_DECIMALS, Wad};

    //
    // Constants
    //

    const LOOP_START: u32 = 1;
    pub const NUM_QUOTE_TOKENS: u32 = 3;

    pub const MIN_TWAP_DURATION: u64 = 60; // seconds; acts as a sanity check

    // A price of exactly one, as an x128 ratio
    const ONE_X128: u256 = 0x100000000000000000000000000000000;

    // Stands in for an oracle token price that no Wad may hold, above every convertible one
    const UNCONVERTIBLE_WAD_PRICE: u128 = Bounded::<u128>::MAX;

    // The tick spacing of every oracle extension pool: Ekubo's maximum, which the extension requires along with a
    // zero fee
    const ORACLE_POOL_TICK_SPACING: u128 = 354892;

    //
    // Storage
    //

    #[storage]
    pub struct Storage {
        // Ekubo oracle extension for reading TWAP
        oracle_extension: IEkuboOracleExtensionDispatcher,
        // The extension's oracle token, which every extension pool pairs with; each quote is
        // composed from two prices against it
        oracle_token: ContractAddress,
        // Ekubo Core, which holds each oracle pool's liquidity
        ekubo_core: IEkuboCoreDispatcher,
        // Collection of quote tokens, in no particular order
        // Starts from 1
        // (idx) -> (token to be quoted per yang)
        quote_tokens: Map<u32, QuoteTokenInfo>,
        // The duration in seconds for reading TWAP from Ekubo
        twap_duration: u64,
        // The oracle token's median price across the quote tokens at each duration, with its quote token's decimals,
        // cached by the first batch of quotes at a timestamp for the later batches at that timestamp; keyed by
        // duration
        median_oracle_token_price: Map<u64, MedianOracleTokenPrice>,
    }

    //
    // Events
    //

    #[event]
    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub enum Event {
        QuoteTokensUpdated: QuoteTokensUpdated,
        TwapDurationUpdated: TwapDurationUpdated,
        UnusableOracleTokenPrice: UnusableOracleTokenPrice,
        UnusableQuoteLeg: UnusableQuoteLeg,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct QuoteTokensUpdated {
        pub quote_tokens: Span<QuoteTokenInfo>,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct TwapDurationUpdated {
        pub old_duration: u64,
        pub new_duration: u64,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct UnusableOracleTokenPrice {
        pub quote_token: ContractAddress,
        pub duration: u64,
        pub price_x128: u256,
    }

    #[derive(Copy, Drop, starknet::Event, PartialEq)]
    pub struct UnusableQuoteLeg {
        pub caller: ContractAddress,
        pub base: ContractAddress,
        pub quote: ContractAddress,
        pub duration: u64,
        pub price_x128: u256,
    }

    //
    // Internal functions
    //

    #[generate_trait]
    pub impl EkuboOracleAdapterHelpers<
        TContractState, +HasComponent<TContractState>,
    > of EkuboOracleAdapterHelpersTrait<TContractState> {
        fn get_ekubo_core(self: @ComponentState<TContractState>) -> IEkuboCoreDispatcher {
            self.ekubo_core.read()
        }

        fn get_oracle_extension(self: @ComponentState<TContractState>) -> IEkuboOracleExtensionDispatcher {
            self.oracle_extension.read()
        }

        fn get_quote_tokens(self: @ComponentState<TContractState>) -> Span<QuoteTokenInfo> {
            let mut quote_tokens: Array<QuoteTokenInfo> = Default::default();
            let mut index: u32 = LOOP_START;
            let end_index = LOOP_START + NUM_QUOTE_TOKENS;
            loop {
                if index == end_index {
                    break quote_tokens.span();
                }
                quote_tokens.append(self.quote_tokens.read(index));
                index += 1;
            }
        }

        fn get_twap_duration(self: @ComponentState<TContractState>) -> u64 {
            self.twap_duration.read()
        }

        // Reads the asset's decimals from the token, for callers without them cached (the receptor). Every quote reads
        // zero where fewer than two of the oracle token's legs are a price, as in `get_median_quotes_for_durations`
        fn get_quotes(self: @ComponentState<TContractState>, asset: ContractAddress) -> Span<Wad> {
            let decimals: u8 = IERC20Dispatcher { contract_address: asset }.decimals();
            let oracle_extension: IEkuboOracleExtensionDispatcher = self.oracle_extension.read();
            let oracle_token: ContractAddress = self.oracle_token.read();
            let quote_tokens: Span<QuoteTokenInfo> = self.get_quote_tokens();
            let twap_duration: u64 = self.twap_duration.read();

            let oracle_token_prices: (u256, u256, u256) = self
                .read_oracle_token_prices(oracle_extension, oracle_token, quote_tokens, twap_duration);
            let (first, second, third): (Wad, Wad, Wad) = if has_usable_median(
                oracle_token_wad_prices(oracle_token_prices, quote_tokens),
            ) {
                self
                    .compose_quotes(
                        oracle_extension,
                        oracle_token,
                        quote_tokens,
                        AssetInfo { address: asset, decimals },
                        twap_duration,
                        oracle_token_prices,
                    )
            } else {
                (Zero::zero(), Zero::zero(), Zero::zero())
            };

            array![first, second, third].span()
        }

        // The median across the quote tokens of each of `assets`' quotes at each of `durations`, indexed
        // [asset][duration]. An asset's quotes are its price in the oracle token times the oracle token's prices in
        // the quote tokens, so the quote token holding the oracle token's median price carries every asset's median:
        // it is found once per duration, and one quote is composed per asset and duration instead of three. Each
        // composed quote is its exact value floored, or 1 wei less, so the result is within 1 wei of the median of
        // all three composed quotes, unless two quote tokens price the oracle token within 1 wei of each other and
        // either may carry the median. Where fewer than two of the oracle token's legs are a price, the oracle token
        // has none, and every quote reads zero, as `get_quotes` returns them. The median and its quote token's
        // decimals are cached per duration: the first batch at a timestamp selects them from the extension's prices,
        // and the later batches at that timestamp take them until `clear_oracle_token_prices`
        fn get_median_quotes_for_durations(
            ref self: ComponentState<TContractState>, assets: Span<AssetInfo>, durations: Span<u64>,
        ) -> Span<Span<Wad>> {
            let now: u64 = get_block_timestamp();
            let oracle_extension: IEkuboOracleExtensionDispatcher = self.oracle_extension.read();
            let oracle_token: ContractAddress = self.oracle_token.read();

            let mut median_oracle_token_prices: Array<(u256, u8)> = Default::default();
            for duration in durations {
                let median_oracle_token_price: (u256, u8) = self
                    .get_median_oracle_token_price(oracle_extension, now, *duration, oracle_token);
                median_oracle_token_prices.append(median_oracle_token_price);
            }
            let median_oracle_token_prices: Span<(u256, u8)> = median_oracle_token_prices.span();

            let mut median_quotes_per_asset: Array<Span<Wad>> = Default::default();
            for asset in assets {
                let AssetInfo { address, decimals }: AssetInfo = *asset;
                let mut median_quotes: Array<Wad> = Default::default();
                let mut median_oracle_token_prices: Span<(u256, u8)> = median_oracle_token_prices;
                for duration in durations {
                    let (oracle_token_price, quote_decimals): (u256, u8) = *median_oracle_token_prices
                        .pop_front()
                        .unwrap();
                    let price_in_oracle_token: u256 = self
                        .price_x128(oracle_extension, address, oracle_token, *duration);
                    let quote: Wad = compose_quote(price_in_oracle_token, oracle_token_price, decimals, quote_decimals);

                    // A missing quote is named for monitoring; the raw reading distinguishes a pair without data
                    // from one parked past the usable bound. A quote is also missing where the oracle token has no
                    // price, which its own legs report
                    if quote.is_zero() && oracle_token_price.is_non_zero() {
                        self.log_unusable_quote_leg(address, oracle_token, *duration, price_in_oracle_token);
                    }

                    median_quotes.append(quote);
                }
                median_quotes_per_asset.append(median_quotes.span());
            }
            median_quotes_per_asset.span()
        }

        // The oracle token's median price at `duration` for `now`, with its quote token's decimals: the median cached
        // at `now` if an earlier batch selected it, otherwise selected from the extension's prices and cached for the
        // later batches. The extension returns the same prices throughout a timestamp, since a swap snapshots the
        // tick that prevailed before it, and the extension and the quote tokens are assumed not to change within the
        // block that cached the median
        fn get_median_oracle_token_price(
            ref self: ComponentState<TContractState>,
            oracle_extension: IEkuboOracleExtensionDispatcher,
            now: u64,
            duration: u64,
            oracle_token: ContractAddress,
        ) -> (u256, u8) {
            let cached: MedianOracleTokenPrice = self.median_oracle_token_price.read(duration);
            if cached.timestamp == now {
                (cached.price, cached.quote_decimals)
            } else {
                let quote_tokens: Span<QuoteTokenInfo> = self.get_quote_tokens();
                let prices: (u256, u256, u256) = self
                    .read_oracle_token_prices(oracle_extension, oracle_token, quote_tokens, duration);
                let wad_prices: (Wad, Wad, Wad) = oracle_token_wad_prices(prices, quote_tokens);

                // A leg whose Wad price is zero or unconvertible is no price: the median outvotes one such leg,
                // and the reading is named for monitoring. The quote tokens and their decimals are configured,
                // so the report holds for any caller. A quote pool without liquidity is not such a leg: Ekubo
                // Core keeps its last tick, which anyone can move for free, so whoever moves it picks which live
                // leg is the median. Every quote token is configured with an oracle pool that has liquidity
                let (first, second, third): (u256, u256, u256) = prices;
                let (first_wad_price, second_wad_price, third_wad_price): (Wad, Wad, Wad) = wad_prices;
                let mut legs: Span<(u256, Wad)> = array![
                    (first, first_wad_price), (second, second_wad_price), (third, third_wad_price),
                ]
                    .span();
                for quote_token in quote_tokens {
                    let (price_x128, wad_price): (u256, Wad) = *legs.pop_front().unwrap();
                    if is_unusable_wad_price(wad_price) {
                        self.emit(UnusableOracleTokenPrice { quote_token: *quote_token.address, duration, price_x128 });
                    }
                }

                let (price, quote_decimals): (u256, u8) = if has_usable_median(wad_prices) {
                    select_median_oracle_token_price(prices, wad_prices, quote_tokens)
                } else {
                    (0, 0)
                };
                self
                    .median_oracle_token_price
                    .write(duration, MedianOracleTokenPrice { timestamp: now, price, quote_decimals });

                (price, quote_decimals)
            }
        }

        // The oracle token's price in each of `quote_tokens` over the last `duration` seconds
        fn read_oracle_token_prices(
            self: @ComponentState<TContractState>,
            oracle_extension: IEkuboOracleExtensionDispatcher,
            oracle_token: ContractAddress,
            quote_tokens: Span<QuoteTokenInfo>,
            duration: u64,
        ) -> (u256, u256, u256) {
            (
                self.price_x128(oracle_extension, oracle_token, (*quote_tokens[0]).address, duration),
                self.price_x128(oracle_extension, oracle_token, (*quote_tokens[1]).address, duration),
                self.price_x128(oracle_extension, oracle_token, (*quote_tokens[2]).address, duration),
            )
        }

        // `asset`'s quote in each of `quote_tokens` over the last `duration` seconds. The extension prices a pair of
        // other tokens by adding their two ticks against its oracle token, so each quote is composed here from the
        // asset's price in the oracle token and the oracle token's price in the quote token, `oracle_token_prices`
        fn compose_quotes(
            self: @ComponentState<TContractState>,
            oracle_extension: IEkuboOracleExtensionDispatcher,
            oracle_token: ContractAddress,
            quote_tokens: Span<QuoteTokenInfo>,
            asset: AssetInfo,
            duration: u64,
            oracle_token_prices: (u256, u256, u256),
        ) -> (Wad, Wad, Wad) {
            let price_in_oracle_token: u256 = self.price_x128(oracle_extension, asset.address, oracle_token, duration);
            let (first, second, third): (u256, u256, u256) = oracle_token_prices;

            (
                compose_quote(price_in_oracle_token, first, asset.decimals, (*quote_tokens[0]).decimals),
                compose_quote(price_in_oracle_token, second, asset.decimals, (*quote_tokens[1]).decimals),
                compose_quote(price_in_oracle_token, third, asset.decimals, (*quote_tokens[2]).decimals),
            )
        }

        // `base`'s price in `quote` over the last `duration` seconds, as an x128 ratio. Composition pairs
        // the oracle token with itself when it is the asset (the EKUBO yang) or a quote token, and no
        // pool pairs a token with itself: exactly one read of those leaves those quotes at the oracle
        // pool's own price, bit for bit. Every other failure of a read reverts the extension — 'Pool not
        // initialized' for a token without an oracle pool, and 'TICK_MAGNITUDE' for a pool held at an
        // extreme tick for the whole window, which an empty pool can be for free, or for a pair it
        // composes from two pools whose ticks add up past the range — so the read rides the raw call
        // instead of the dispatcher, which propagates a revert, and a failed read answers as a pair
        // without data does: zero, its leg outvoted, its quote missing or its agreement pair diverged,
        // instead of the failure aborting the update for every yang. Quote tokens, assets and reference
        // counterparts are still configured with an oracle pool that has liquidity, so a failed read is
        // the anomaly it reports as
        fn price_x128(
            self: @ComponentState<TContractState>,
            oracle_extension: IEkuboOracleExtensionDispatcher,
            base: ContractAddress,
            quote: ContractAddress,
            duration: u64,
        ) -> u256 {
            if base == quote {
                return ONE_X128;
            }

            let reading: SyscallResult<Span<felt252>> = call_contract_syscall(
                oracle_extension.contract_address,
                selector!("get_price_x128_over_last"),
                array![base.into(), quote.into(), duration.into()].span(),
            );

            match reading {
                Result::Ok(mut returndata) => Serde::deserialize(ref returndata),
                Result::Err(_) => Option::None,
            }.unwrap_or(Zero::zero())
        }

        // The caller supplies the decimals the leg was priced with, so the report names the caller
        fn log_unusable_quote_leg(
            ref self: ComponentState<TContractState>,
            base: ContractAddress,
            quote: ContractAddress,
            duration: u64,
            price_x128: u256,
        ) {
            self.emit(UnusableQuoteLeg { caller: get_caller_address(), base, quote, duration, price_x128 });
        }

        // Zeroes the cached medians at each of `durations`, so an update that clears them once its batches are done
        // leaves no state diff, however many batches it ran
        fn clear_oracle_token_prices(ref self: ComponentState<TContractState>, durations: Span<u64>) {
            for duration in durations {
                self.median_oracle_token_price.write(*duration, Default::default());
            }
        }

        fn set_ekubo_core(ref self: ComponentState<TContractState>, ekubo_core: ContractAddress) {
            assert(ekubo_core.is_non_zero(), 'EOC: Zero address for core');

            self.ekubo_core.write(IEkuboCoreDispatcher { contract_address: ekubo_core });
        }

        fn set_oracle_extension(ref self: ComponentState<TContractState>, oracle_extension: ContractAddress) {
            assert(oracle_extension.is_non_zero(), 'EOC: Zero address for extension');

            let oracle_extension: IEkuboOracleExtensionDispatcher = IEkuboOracleExtensionDispatcher {
                contract_address: oracle_extension,
            };
            let oracle_token: ContractAddress = oracle_extension.get_oracle_token();
            assert(oracle_token.is_non_zero(), 'EOC: Zero oracle token');

            self.oracle_extension.write(oracle_extension);
            self.oracle_token.write(oracle_token);
        }

        // Every update reads the oracle token's price in each quote token. A quote pool without liquidity keeps a
        // tick that anyone can move for free, a TWAP window longer than the pool's history makes the read revert, and
        // a repeated token turns the median of three into the vote of one pool, so each fails here instead
        fn set_quote_tokens(ref self: ComponentState<TContractState>, quote_tokens: Span<ContractAddress>) {
            assert(quote_tokens.len() == NUM_QUOTE_TOKENS, 'EOC: Not 3 quote tokens');
            let (first, second, third): (ContractAddress, ContractAddress, ContractAddress) = (
                *quote_tokens[0], *quote_tokens[1], *quote_tokens[2],
            );
            assert(first != second && first != third && second != third, 'EOC: Repeated quote token');

            let ekubo_core: IEkuboCoreDispatcher = self.ekubo_core.read();
            let oracle_extension: IEkuboOracleExtensionDispatcher = self.oracle_extension.read();
            let oracle_token: ContractAddress = self.oracle_token.read();
            let twap_duration: u64 = self.twap_duration.read();

            let mut index = LOOP_START;
            let mut quote_tokens_info: Array<QuoteTokenInfo> = Default::default();
            for quote_token in quote_tokens {
                let token = IERC20Dispatcher { contract_address: *quote_token };
                let decimals: u8 = token.decimals();
                assert(decimals <= WAD_DECIMALS, 'EOC: Too many decimals');

                // The oracle token prices at exactly one in itself, without a pool
                if *quote_token != oracle_token {
                    let pool_key: PoolKey = oracle_pool_key(
                        oracle_extension.contract_address, oracle_token, *quote_token,
                    );
                    assert(ekubo_core.get_pool_liquidity(pool_key).is_non_zero(), 'EOC: Empty quote pool');

                    let price: u256 = oracle_extension
                        .get_price_x128_over_last(oracle_token, *quote_token, twap_duration);
                    assert(price.is_non_zero(), 'EOC: Quote leg unavailable');
                }

                let quote_token_info = QuoteTokenInfo { address: *quote_token, decimals };
                self.quote_tokens.write(index, quote_token_info);
                quote_tokens_info.append(quote_token_info);
                index += 1;
            }

            self.emit(QuoteTokensUpdated { quote_tokens: quote_tokens_info.span() });
        }

        fn set_twap_duration(ref self: ComponentState<TContractState>, twap_duration: u64) {
            assert(twap_duration >= MIN_TWAP_DURATION, 'EOC: TWAP duration too low');

            let old_duration: u64 = self.twap_duration.read();
            self.twap_duration.write(twap_duration);

            self.emit(TwapDurationUpdated { old_duration, new_duration: twap_duration });
        }
    }

    // The oracle extension's pool of `token` against the oracle token: the pair sorted by address, in the one shape the
    // extension accepts
    pub fn oracle_pool_key(
        oracle_extension: ContractAddress, oracle_token: ContractAddress, token: ContractAddress,
    ) -> PoolKey {
        let (token0, token1): (ContractAddress, ContractAddress) = if token < oracle_token {
            (token, oracle_token)
        } else {
            (oracle_token, token)
        };

        PoolKey { token0, token1, fee: 0, tick_spacing: ORACLE_POOL_TICK_SPACING, extension: oracle_extension }
    }

    // Each leg's price restated as a Wad at its quote token's decimals, so that legs in quote tokens of different
    // decimals compare. The oracle token's own decimals scale all three alike, so 18, EKUBO's, stands in for them
    fn oracle_token_wad_prices(prices: (u256, u256, u256), quote_tokens: Span<QuoteTokenInfo>) -> (Wad, Wad, Wad) {
        let (first, second, third): (u256, u256, u256) = prices;
        (
            oracle_token_wad_price(first, (*quote_tokens[0]).decimals),
            oracle_token_wad_price(second, (*quote_tokens[1]).decimals),
            oracle_token_wad_price(third, (*quote_tokens[2]).decimals),
        )
    }

    fn is_unusable_wad_price(wad_price: Wad) -> bool {
        wad_price.is_zero() || wad_price == UNCONVERTIBLE_WAD_PRICE.into()
    }

    // The median of the oracle token's three legs is a price while at most one leg is not, which the other two
    // outvote. With two such legs the median is one of them, or the one price left, which no other leg confirms
    fn has_usable_median(wad_prices: (Wad, Wad, Wad)) -> bool {
        let (first, second, third): (Wad, Wad, Wad) = wad_prices;
        let mut unusable_legs: u8 = 0;
        for wad_price in array![first, second, third] {
            if is_unusable_wad_price(wad_price) {
                unusable_legs += 1;
            }
        }

        unusable_legs < 2
    }

    // The oracle token's median price across `quote_tokens` by Wad price, with the decimals of the quote token it is
    // priced in
    fn select_median_oracle_token_price(
        prices: (u256, u256, u256), wad_prices: (Wad, Wad, Wad), quote_tokens: Span<QuoteTokenInfo>,
    ) -> (u256, u8) {
        let (first, second, third): (u256, u256, u256) = prices;
        let (first_wad_price, second_wad_price, _): (Wad, Wad, Wad) = wad_prices;
        let median_wad_price: Wad = median_of_three(wad_prices);

        if median_wad_price == first_wad_price {
            (first, (*quote_tokens[0]).decimals)
        } else if median_wad_price == second_wad_price {
            (second, (*quote_tokens[1]).decimals)
        } else {
            (third, (*quote_tokens[2]).decimals)
        }
    }

    // The product of two x128 ratios, or `None` once it exceeds 2^256: the extension's own quote of
    // such a pair reverts, so the composed price lies past every pool's range
    fn mul_x128(lhs: u256, rhs: u256) -> Option<u256> {
        let product: u512 = lhs.wide_mul(rhs);
        if product.limb3.is_non_zero() {
            return Option::None;
        }

        Option::Some(u256 { low: product.limb1, high: product.limb2 })
    }

    // An asset's quote from its price in the oracle token and the oracle token's price in a quote
    // token. A quote that cannot be composed, or whose magnitude no Wad may hold, is a missing
    // quote: zero, as an empty pair reads
    fn compose_quote(price_in_oracle_token: u256, oracle_token_price: u256, decimals: u8, quote_decimals: u8) -> Wad {
        match mul_x128(price_in_oracle_token, oracle_token_price) {
            Option::Some(quote) => checked_convert_ekubo_oracle_price_to_wad(quote, decimals, quote_decimals)
                .unwrap_or(Zero::zero()),
            Option::None => Zero::zero(),
        }
    }

    // The oracle token's price in a quote token as a Wad, for comparing legs only: an unconvertible price takes the
    // highest Wad price, so the other two legs outvote it as they do a zero one
    fn oracle_token_wad_price(price: u256, quote_decimals: u8) -> Wad {
        checked_convert_ekubo_oracle_price_to_wad(price, WAD_DECIMALS, quote_decimals)
            .unwrap_or(UNCONVERTIBLE_WAD_PRICE.into())
    }
}
