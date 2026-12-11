pub mod ekubo_roles {
    pub const SET_ORACLE_EXTENSION: u128 = 1;
    pub const SET_QUOTE_TOKENS: u128 = 2;
    pub const SET_TWAP_DURATION: u128 = 4;

    pub const ADMIN: u128 = SET_ORACLE_EXTENSION + SET_QUOTE_TOKENS + SET_TWAP_DURATION;
}

pub mod independent_adapter_roles {
    pub const SET_PAIR_SETTINGS: u128 = 1;
    pub const SET_PRICE_VALIDITY_THRESHOLDS: u128 = 2;
    pub const SET_EKUBO_ORACLE: u128 = 4;
    pub const SET_EPSILON: u128 = 8;
    pub const FETCH: u128 = 16;

    pub const ADMIN: u128 = SET_PAIR_SETTINGS + SET_PRICE_VALIDITY_THRESHOLDS + SET_EKUBO_ORACLE + SET_EPSILON;
}

pub mod native_adapter_roles {
    pub const SET_REFERENCE_POOL: u128 = 1;
    pub const FETCH: u128 = 2;

    pub const ADMIN: u128 = SET_REFERENCE_POOL;
}
