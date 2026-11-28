use core::num::traits::{Pow, WideMul, Zero};
use wadray::{RAY_ONE, Ray, WAD_DECIMALS, Wad, rmul_rw, u128_rdiv, u128_rmul};

// The Gate, the Sentinel and the Transmuters compile `fixed_point_to_wad` and `wad_to_fixed_point`
// as deployed, so both stay unchanged; the oracle stack converts with `pragma_price_to_wad`
pub fn fixed_point_to_wad(n: u128, decimals: u8) -> Wad {
    assert(decimals <= WAD_DECIMALS, 'More than 18 decimals');
    let scale: u128 = 10_u128.pow((WAD_DECIMALS - decimals).into());
    (n * scale).into()
}

pub fn wad_to_fixed_point(n: Wad, decimals: u8) -> u128 {
    assert(decimals <= WAD_DECIMALS, 'More than 18 decimals');
    let scale: u128 = 10_u128.pow((WAD_DECIMALS - decimals).into());
    n.into() / scale
}

#[inline(always)]
pub fn scale_u128_by_ray(lhs: u128, rhs: Ray) -> u128 {
    u128_rmul(lhs, rhs.into())
}

#[inline(always)]
pub fn div_u128_by_ray(lhs: u128, rhs: Ray) -> u128 {
    u128_rdiv(lhs, rhs.into())
}

// `lhs` scaled by the ratio of two Wads. The manual u256 fraction is deliberate: an in-type
// composition (`rmul_wr(lhs, rdiv_ww(numerator, denominator))`) truncates twice — once per
// operation — and pays two wide multiplications and two divisions for an approximate result;
// this form truncates once and is exact
#[inline(always)]
pub fn scale_wad_by_ratio(lhs: Wad, numerator: Wad, denominator: Wad) -> Wad {
    let lhs: u128 = lhs.into();
    let denominator: u128 = denominator.into();
    let scaled: u256 = lhs.wide_mul(numerator.into()) / denominator.into();
    let scaled: u128 = scaled.try_into().unwrap();

    scaled.into()
}

// See https://docs.ekubo.org/integration-guides/reference/reading-pool-price
// for conversion of x128 values from the Ekubo Core. However, take note that
// Ekubo oracle extension already gives the squared price.
pub fn convert_ekubo_oracle_price_to_wad(n: u256, base_decimals: u8, quote_decimals: u8) -> Wad {
    // n * 10^(18 + base - quote) / 2^128, exactly and without a 256-bit division: the high limb
    // scales directly, and the low limb contributes the high limb of its 256-bit product
    let scale: u128 = pow10(WAD_DECIMALS + base_decimals - quote_decimals);
    (n.high * scale + n.low.wide_mul(scale).high).into()
}

// A 0.128 fixed-point fraction, for Ekubo's values e.g. pool fee (1% is 2^128 / 100), as a Ray:
// n * 10^27 / 2^128, the high limb of the 256-bit product
pub fn x128_to_ray(n: u128) -> Ray {
    n.wide_mul(RAY_ONE).high.into()
}

// Pragma reports a price in fixed point with `decimals` decimals
#[inline(always)]
pub fn pragma_price_to_wad(price: u128, decimals: u32) -> Wad {
    let decimals: u8 = decimals.try_into().unwrap();
    assert(decimals <= WAD_DECIMALS, 'More than 18 decimals');

    (price * pow10(WAD_DECIMALS - decimals)).into()
}

// Deviation test used by the oracle stack: true iff `a` differs from `reference` by more
// than `tolerance` (a Ray fraction) of `reference`, i.e. |a − reference| > reference × tol.
// A zero `reference` counts as exceeded.
pub fn deviation_exceeds(a: Wad, reference: Wad, tolerance: Ray) -> bool {
    if reference.is_zero() {
        return true;
    }
    let diff: Wad = if a > reference {
        a - reference
    } else {
        reference - a
    };
    diff > rmul_rw(tolerance, reference)
}

// At most three comparisons: with `a` and `b` ordered, `c` lies below, between or above them
pub fn median_of_three<T, impl TPartialOrd: PartialOrd<T>, impl TDrop: Drop<T>, impl TCopy: Copy<T>>(
    values: (T, T, T),
) -> T {
    let (a, b, c): (T, T, T) = values;

    if a <= b {
        if b <= c {
            b
        } else if a <= c {
            c
        } else {
            a
        }
    } else if a <= c {
        a
    } else if b <= c {
        c
    } else {
        b
    }
}

// 10^exponent by lookup, for exponents up to 36 (18 + 18 decimals); `pow` costs more than the
// whole table. A larger exponent means a token past 18 decimals, which configuration rejects
pub fn pow10(exponent: u8) -> u128 {
    match exponent {
        0 => 1,
        1 => 10,
        2 => 100,
        3 => 1000,
        4 => 10000,
        5 => 100000,
        6 => 1000000,
        7 => 10000000,
        8 => 100000000,
        9 => 1000000000,
        10 => 10000000000,
        11 => 100000000000,
        12 => 1000000000000,
        13 => 10000000000000,
        14 => 100000000000000,
        15 => 1000000000000000,
        16 => 10000000000000000,
        17 => 100000000000000000,
        18 => 1000000000000000000,
        19 => 10000000000000000000,
        20 => 100000000000000000000,
        21 => 1000000000000000000000,
        22 => 10000000000000000000000,
        23 => 100000000000000000000000,
        24 => 1000000000000000000000000,
        25 => 10000000000000000000000000,
        26 => 100000000000000000000000000,
        27 => 1000000000000000000000000000,
        28 => 10000000000000000000000000000,
        29 => 100000000000000000000000000000,
        30 => 1000000000000000000000000000000,
        31 => 10000000000000000000000000000000,
        32 => 100000000000000000000000000000000,
        33 => 1000000000000000000000000000000000,
        34 => 10000000000000000000000000000000000,
        35 => 100000000000000000000000000000000000,
        36 => 1000000000000000000000000000000000000,
        _ => core::panic_with_felt252('pow10 out of range'),
    }
}
