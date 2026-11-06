mod test_math {
    use opus::tests::common::assert_equalish;
    use opus::utils::math::{convert_ekubo_oracle_price_to_wad, deviation_exceeds, median_of_three};
    use wadray::{RAY_ONE, RAY_PERCENT, Ray, Wad};

    #[test]
    fn test_convert_ekubo_oracle_price_to_wad() {
        let error_margin: Wad = 200_u128.into();

        // First segment: base asset decimals (18) >= quote asset decimals

        // 18 decimals
        let x128_val: u256 = 340351451218700252552422283729072753607;
        let actual: Wad = convert_ekubo_oracle_price_to_wad(x128_val, 18, 18);
        let expected: Wad = 1000203020504373800_u128.into();
        assert_equalish(actual, expected, error_margin, 'wrong x128 -> wad #1');

        let x128_val: u256 = 339351451218700252552422283729072753607;
        let actual: Wad = convert_ekubo_oracle_price_to_wad(x128_val, 18, 18);
        let expected: Wad = 997264284627318000_u128.into();
        assert_equalish(actual, expected, error_margin, 'wrong x128 -> wad #2');

        // 6 decimals
        let x128_val: u256 = 340245254854570020996364378;
        let actual: Wad = convert_ekubo_oracle_price_to_wad(x128_val, 18, 6);
        let expected: Wad = 999890937439091300_u128.into();
        assert_equalish(actual, expected, error_margin, 'wrong x128 -> wad #3');

        let x128_val: u256 = 341245254854570020996364378;
        let actual: Wad = convert_ekubo_oracle_price_to_wad(x128_val, 18, 6);
        let expected: Wad = 1002829673316147100_u128.into();
        assert_equalish(actual, expected, error_margin, 'wrong x128 -> wad #4');

        // Second segment: base asset decimals < quote asset decimals (18)

        // 6 decimals
        let x128_val: u256 = 88397018286004152788406389410990271944458724276;
        let actual = convert_ekubo_oracle_price_to_wad(x128_val, 6, 18);
        let expected: Wad = 259775489061830_u128.into(); // USDC/ETH price: 0.00025...
        assert_equalish(actual, expected, error_margin, 'wrong x128 -> wad #5');

        // 8 decimals
        let x128_val: u256 = 91518349125612368443571711893252661971104731310540;
        let actual = convert_ekubo_oracle_price_to_wad(x128_val, 8, 18);
        let expected: Wad = 26894825598434793657_u128.into(); // WBTC/ETH price: 26.89...
        assert_equalish(actual, expected, error_margin, 'wrong x128 -> wad #6');

        // 18 decimals
        let x128_val: u256 = 50675139689807561015903026885413648;
        let actual = convert_ekubo_oracle_price_to_wad(x128_val, 18, 18);
        let expected: Wad = 148920851081247_u128.into(); // STRK/ETH price: 0.00014...
        assert_equalish(actual, expected, error_margin, 'wrong x128 -> wad #7');
    }

    #[test]
    fn test_median_of_three() {
        let values: Span<u128> = array![1, 2, 3].span();
        assert_eq!(median_of_three(values), 2, "wrong median #1");

        let values: Span<u128> = array![2, 2, 3].span();
        assert_eq!(median_of_three(values), 2, "wrong median #1");

        let values: Span<u128> = array![2, 2, 2].span();
        assert_eq!(median_of_three(values), 2, "wrong median #1");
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
        assert(below == above, 'band not symmetric');
        if above {
            assert(deviation_exceeds((reference + distance + 1).into(), reference.into(), tolerance), 'not monotone');
        }
    }
}
