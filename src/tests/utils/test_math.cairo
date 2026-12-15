mod test_math {
    use core::cmp::{max, min};
    use core::num::traits::{Bounded, Pow, Zero};
    use opus::utils::math::{
        MAX_USABLE_PRICE, checked_convert_ekubo_oracle_price_to_wad, checked_pragma_price_to_wad,
        checked_scale_wad_by_ratio, deviation_exceeds, median_of_three, saturating_scale_wad_by_ratio,
        scale_wad_by_ratio, x128_to_ray,
    };
    use wadray::{RAY_ONE, RAY_PERCENT, Ray, WAD_ONE, Wad};

    // Each expected value is Python's `int(Decimal(n) / 2**128 * 10**(18 + base - quote))` for the
    // x128 price `n`: the exact floor, which the conversion returns to the wei
    #[test]
    fn test_checked_convert_ekubo_oracle_price_to_wad() {
        // First segment: base asset decimals (18) >= quote asset decimals

        // 18 decimals
        let x128_val: u256 = 340351451218700252552422283729072753607;
        let actual: Wad = checked_convert_ekubo_oracle_price_to_wad(x128_val, 18, 18).unwrap();
        let expected: Wad = 1000203020504373769_u128.into();
        assert_eq!(actual, expected, "wrong x128 -> wad #1");

        let x128_val: u256 = 339351451218700252552422283729072753607;
        let actual: Wad = checked_convert_ekubo_oracle_price_to_wad(x128_val, 18, 18).unwrap();
        let expected: Wad = 997264284627318050_u128.into();
        assert_eq!(actual, expected, "wrong x128 -> wad #2");

        // 6 decimals
        let x128_val: u256 = 340245254854570020996364378;
        let actual: Wad = checked_convert_ekubo_oracle_price_to_wad(x128_val, 18, 6).unwrap();
        let expected: Wad = 999890937439091385_u128.into();
        assert_eq!(actual, expected, "wrong x128 -> wad #3");

        let x128_val: u256 = 341245254854570020996364378;
        let actual: Wad = checked_convert_ekubo_oracle_price_to_wad(x128_val, 18, 6).unwrap();
        let expected: Wad = 1002829673316147103_u128.into();
        assert_eq!(actual, expected, "wrong x128 -> wad #4");

        // Second segment: base asset decimals < quote asset decimals (18)

        // 6 decimals
        let x128_val: u256 = 88397018286004152788406389410990271944458724276;
        let actual = checked_convert_ekubo_oracle_price_to_wad(x128_val, 6, 18).unwrap();
        let expected: Wad = 259775489061830_u128.into(); // USDC/ETH price: 0.00025...
        assert_eq!(actual, expected, "wrong x128 -> wad #5");

        // 8 decimals
        let x128_val: u256 = 91518349125612368443571711893252661971104731310540;
        let actual = checked_convert_ekubo_oracle_price_to_wad(x128_val, 8, 18).unwrap();
        let expected: Wad = 26894825598434793657_u128.into(); // WBTC/ETH price: 26.89...
        assert_eq!(actual, expected, "wrong x128 -> wad #6");

        // 18 decimals
        let x128_val: u256 = 50675139689807561015903026885413648;
        let actual = checked_convert_ekubo_oracle_price_to_wad(x128_val, 18, 18).unwrap();
        let expected: Wad = 148920851081247_u128.into(); // STRK/ETH price: 0.00014...
        assert_eq!(actual, expected, "wrong x128 -> wad #7");
    }

    // The table-and-limbs conversion equals the plain formula n * 10^(18 + base - quote) / 2^128
    // for every pair of decimals up to 18, at limb-extreme prices: one wei, a full low limb, the
    // first high-limb bit, and the widest price that stays below the usable bound at the 10^36
    // scale. A price whose plain value passes the bound converts to `None` at every scale
    #[test]
    fn test_checked_convert_ekubo_oracle_price_to_wad_every_decimals_pair() {
        let two_pow_128: u256 = 0x100000000000000000000000000000000;
        let prices: Span<u256> = array![1, two_pow_128 - 1, two_pow_128, 340 * two_pow_128 - 1].span();

        let mut base_decimals: u8 = 0;
        while base_decimals != 19 {
            let mut quote_decimals: u8 = 0;
            while quote_decimals != 19 {
                let scale: u256 = 10_u256.pow((18 + base_decimals - quote_decimals).into());
                let widest_usable: u256 = MAX_USABLE_PRICE.into() * two_pow_128 / scale;
                let mut candidates: Array<u256> = Default::default();
                candidates.append(*prices.at(0));
                candidates.append(*prices.at(1));
                candidates.append(*prices.at(2));
                candidates.append(*prices.at(3));
                candidates.append(widest_usable);
                for price in candidates.span() {
                    let plain: u256 = *price * scale / two_pow_128;
                    let converted: Option<u128> =
                        match checked_convert_ekubo_oracle_price_to_wad(*price, base_decimals, quote_decimals) {
                        Option::Some(wad) => Option::Some(wad.into()),
                        Option::None => Option::None,
                    };
                    if plain <= MAX_USABLE_PRICE.into() {
                        let expected: u128 = plain.try_into().unwrap();
                        assert_eq!(converted, Option::Some(expected), "conversion differs from the plain formula");
                    } else {
                        assert_eq!(converted, Option::None, "a magnitude past the bound converted");
                    }
                }
                quote_decimals += 1;
            }
            base_decimals += 1;
        }
    }

    // The usable bound is a ceiling on the whole price: the raw value that converts to exactly
    // `MAX_USABLE_PRICE` still converts, the step above it does not, and a magnitude past the Wad
    // ceiling overflows the limbs rather than the bound
    #[test]
    fn test_checked_convert_ekubo_oracle_price_to_wad_bounds_magnitude() {
        let two_pow_128: u256 = 0x100000000000000000000000000000000;

        // at 18/18 the raw ratio converts one for one into the Wad's raw value
        let at_bound: u256 = 10_u256.pow(12) * two_pow_128;
        assert_eq!(
            checked_convert_ekubo_oracle_price_to_wad(at_bound, 18, 18),
            Option::Some(MAX_USABLE_PRICE.into()),
            "the bound itself should convert",
        );
        assert(
            checked_convert_ekubo_oracle_price_to_wad(at_bound + two_pow_128, 18, 18).is_none(), 'one above the bound',
        );

        assert(
            checked_convert_ekubo_oracle_price_to_wad(Bounded::<u256>::MAX, 18, 18).is_none(), 'past the Wad ceiling',
        );
    }

    // A scale past 10^36 means a token past 18 decimals, which configuration rejects everywhere
    #[test]
    #[should_panic(expected: 'pow10 out of range')]
    fn test_checked_convert_ekubo_oracle_price_to_wad_more_than_18_decimals_fail() {
        let _wad: Option<Wad> = checked_convert_ekubo_oracle_price_to_wad(0x100000000000000000000000000000000, 19, 0);
    }

    // Every decimals up to 18 scales by exactly 10^(18 - decimals): the largest price whose
    // scaled value stays at the bound converts to exactly the bound, and one unit of price above
    // it does not
    #[test]
    fn test_checked_pragma_price_to_wad_every_decimals() {
        let mut decimals: u32 = 0;
        while decimals != 19 {
            let scale: u128 = 10_u128.pow(18 - decimals);
            let at_bound: u128 = MAX_USABLE_PRICE / scale;
            assert_eq!(
                checked_pragma_price_to_wad(at_bound, decimals),
                Option::Some((at_bound * scale).into()),
                "price scaled wrongly",
            );
            assert(checked_pragma_price_to_wad(at_bound + 1, decimals).is_none(), 'past usable bound');
            decimals += 1;
        }
    }

    // Decimals past 18 come only from a faulty reading and read as unusable, at any magnitude
    #[test]
    fn test_checked_pragma_price_to_wad_more_than_18_decimals() {
        assert(checked_pragma_price_to_wad(WAD_ONE, 19).is_none(), 'decimals past 18');
        assert(checked_pragma_price_to_wad(1, Bounded::<u32>::MAX).is_none(), 'decimals at u32 max');
    }


    // Every order of three values, ties included, against the closed form max(min(a, b), min(max(a, b), c))
    #[test]
    fn test_median_of_three() {
        let values: Span<u128> = array![1, 2, 3].span();
        for a in values {
            for b in values {
                for c in values {
                    let expected: u128 = max(min(*a, *b), min(max(*a, *b), *c));
                    assert_eq!(median_of_three((*a, *b, *c)), expected, "wrong median");
                }
            }
        }
    }

    // A 0.128 fraction, as Ekubo encodes a pool fee: 1% is 2^128 / 100
    #[test]
    fn test_x128_to_ray() {
        let two_pow_128: u256 = 0x100000000000000000000000000000000;

        assert_eq!(x128_to_ray(0), Zero::zero(), "wrong zero");
        // binary fractions convert exactly
        let half: u128 = (two_pow_128 / 2).try_into().unwrap();
        assert_eq!(x128_to_ray(half), (RAY_ONE / 2).into(), "wrong 50%");
        let thirty_second: u128 = (two_pow_128 / 32).try_into().unwrap();
        assert_eq!(x128_to_ray(thirty_second), (RAY_ONE / 32).into(), "wrong 3.125%");
        // a decimal fraction floors to the Ray below it
        let one_percent: u128 = (two_pow_128 / 100).try_into().unwrap();
        assert_eq!(x128_to_ray(one_percent), (RAY_PERCENT - 1).into(), "wrong 1%");
        // the largest fraction stays below one
        assert_eq!(x128_to_ray(Bounded::MAX), (RAY_ONE - 1).into(), "wrong maximum");
    }

    // One product and one division: a value scaled by a ratio of itself is the numerator exactly,
    // the quotient is truncated once, and the product is taken at its full width
    #[test]
    fn test_scale_wad_by_ratio() {
        let value: Wad = 100000000000000000001_u128.into();
        let numerator: Wad = 133333333332222222200_u128.into();
        assert_eq!(scale_wad_by_ratio(value, numerator, value), numerator, "wrong ratio of itself");

        assert_eq!(scale_wad_by_ratio(10_u128.into(), 2_u128.into(), 3_u128.into()), 6_u128.into(), "wrong truncation");

        let max: Wad = Bounded::<u128>::MAX.into();
        assert_eq!(scale_wad_by_ratio(max, max, max), max, "wrong full-width product");
    }

    // The checked form is the scaling wherever the quotient fits a Wad, and `None` from the first value past the
    // ceiling; the saturating form answers the ceiling there
    #[test]
    fn test_checked_and_saturating_scale_wad_by_ratio_at_wad_ceiling() {
        let max: Wad = Bounded::<u128>::MAX.into();
        let one: Wad = WAD_ONE.into();
        let two: Wad = (2 * WAD_ONE).into();

        assert_eq!(checked_scale_wad_by_ratio(max, one, one), Option::Some(max), "ceiling itself rejected");
        assert_eq!(saturating_scale_wad_by_ratio(max, one, one), max, "ceiling itself not kept");

        // the quotient is truncated before it is compared, so a product one wei of numerator past the ceiling fits
        let just_over: Wad = (WAD_ONE + 1).into();
        assert_eq!(checked_scale_wad_by_ratio(max, just_over, just_over), Option::Some(max), "ratio of one rejected");

        assert_eq!(checked_scale_wad_by_ratio(max, two, one), Option::None, "past the ceiling accepted");
        assert_eq!(saturating_scale_wad_by_ratio(max, two, one), max, "not saturated");

        let half: Wad = (Bounded::<u128>::MAX / 2 + 1).into();
        assert_eq!(checked_scale_wad_by_ratio(half, two, one), Option::None, "first value past the ceiling accepted");
        assert_eq!(
            checked_scale_wad_by_ratio((Bounded::<u128>::MAX / 2).into(), two, one),
            Option::Some((Bounded::<u128>::MAX - 1).into()),
            "last value under the ceiling rejected",
        );
    }

    // The three forms agree wherever the quotient fits: the checked form is `Some` of the scaling and the saturating
    // form is the scaling, and past the ceiling the checked form is `None` and the saturating form the ceiling
    #[test]
    #[fuzzer(runs: 256, seed: 20261215)]
    fn test_scale_wad_by_ratio_forms_agree(value: u128, numerator: u128, denominator: u128) {
        let denominator: u128 = max(denominator, 1);
        let quotient: u256 = value.into() * numerator.into() / denominator.into();
        let value: Wad = value.into();
        let numerator: Wad = numerator.into();
        let denominator: Wad = denominator.into();

        let checked: Option<Wad> = checked_scale_wad_by_ratio(value, numerator, denominator);
        let saturating: Wad = saturating_scale_wad_by_ratio(value, numerator, denominator);
        if quotient <= Bounded::<u128>::MAX.into() {
            let expected: Wad = scale_wad_by_ratio(value, numerator, denominator);
            let quotient: u128 = quotient.try_into().unwrap();
            assert_eq!(expected, quotient.into(), "scaling is not the truncated quotient");
            assert_eq!(checked, Option::Some(expected), "checked form disagrees");
            assert_eq!(saturating, expected, "saturating form disagrees");
        } else {
            assert_eq!(checked, Option::None, "checked form past the ceiling");
            assert_eq!(saturating, Bounded::<u128>::MAX.into(), "saturating form past the ceiling");
        }
    }

    #[test]
    fn test_deviation_exceeds() {
        let tol: Ray = (4 * RAY_PERCENT).into(); // 4%
        let reference: Wad = (100 * wadray::WAD_ONE).into();

        // equal values -> not exceeded
        assert(!deviation_exceeds(reference, reference, tol), 'wrong deviation #1');

        // exactly at tolerance (104e18) -> not exceeded; one above -> exceeded
        let at_tol: Wad = (104 * wadray::WAD_ONE).into();
        assert(!deviation_exceeds(at_tol, reference, tol), 'wrong deviation #2');
        assert(deviation_exceeds(at_tol + 1_u128.into(), reference, tol), 'wrong deviation #3');

        // exactly at tolerance below (96e18) -> not exceeded; one below -> exceeded
        let at_tol_below: Wad = (96 * wadray::WAD_ONE).into();
        assert(!deviation_exceeds(at_tol_below, reference, tol), 'wrong deviation #4');
        assert(deviation_exceeds(at_tol_below - 1_u128.into(), reference, tol), 'wrong deviation #5');

        // zero reference -> always exceeded, including a == 0
        let zero: Wad = 0_u128.into();
        assert(deviation_exceeds(reference, zero, tol), 'wrong deviation #6');
        assert(deviation_exceeds(zero, zero, tol), 'wrong deviation #7');

        // a zero value against a positive reference deviates by 100% of it: exceeded
        assert(deviation_exceeds(zero, reference, tol), 'wrong deviation #8');

        // zero tolerance: only an exact match is within it
        let no_tol: Ray = 0_u128.into();
        assert(!deviation_exceeds(reference, reference, no_tol), 'wrong deviation #9');
        assert(deviation_exceeds(reference + 1_u128.into(), reference, no_tol), 'wrong deviation #10');
        assert(deviation_exceeds(reference - 1_u128.into(), reference, no_tol), 'wrong deviation #11');
    }

    // Property: the tolerance band is symmetric around the reference, and exceeding it is
    // monotone in the distance from the reference
    #[test]
    #[fuzzer(runs: 256, seed: 20261105)]
    fn test_deviation_exceeds_symmetric_and_monotone(reference: u128, distance: u128, tolerance: u128) {
        let reference: u128 = reference % 0x1000000000000000000000000 + 1; // (0, 2^96]
        let distance: u128 = distance % reference; // the value below stays positive
        let tolerance: Ray = (tolerance % (RAY_ONE + 1)).into(); // [0%, 100%]

        let below: bool = deviation_exceeds((reference - distance).into(), reference.into(), tolerance);
        let above: bool = deviation_exceeds((reference + distance).into(), reference.into(), tolerance);
        assert_eq!(below, above, "band not symmetric");
        if above {
            assert(deviation_exceeds((reference + distance + 1).into(), reference.into(), tolerance), 'not monotone');
        }
    }
}
