pub mod ekubo_roles {
    pub const SET_ORACLE_EXTENSION: u128 = 1;
    pub const SET_QUOTE_TOKENS: u128 = 2;
    pub const SET_TWAP_DURATION: u128 = 4;

    pub const ADMIN: u128 = SET_ORACLE_EXTENSION + SET_QUOTE_TOKENS + SET_TWAP_DURATION;
}

pub mod independent_oracle_roles {
    pub const SET_ASSET_CONFIG: u128 = 1;
    pub const SET_FRESHNESS: u128 = 2;
    pub const SET_EKUBO_ORACLE: u128 = 4;

    pub const ADMIN: u128 = SET_ASSET_CONFIG + SET_FRESHNESS + SET_EKUBO_ORACLE;
}

pub mod native_oracle_roles {
    pub const SET_ASSET_CONFIG: u128 = 1;
    pub const SET_EKUBO_ORACLE: u128 = 2;

    pub const ADMIN: u128 = SET_ASSET_CONFIG + SET_EKUBO_ORACLE;
}
