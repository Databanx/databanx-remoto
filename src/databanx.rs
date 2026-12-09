//! Databanx Remoto: the end-customer build of RustDesk used by Databanx support.
//!
//! Everything a signed `custom.txt` would carry is fixed here at build time, so the
//! customer never configures anything and cannot point the client elsewhere.

use base::config::keys;
use hbb_common::config;
use std::collections::HashMap;

pub const APP_NAME: &str = "DatabanxRemoto";
pub const RENDEZVOUS_SERVER: &str = "remoto.databanx.com.br";
pub const SERVER_PUBLIC_KEY: &str = "XFHtCgwibchXkDMEXYhZKga9qIDfqOGgOfmGexGoLRc=";

/// Hard option checked by the server-side login flow: a correct password is not enough,
/// the customer still has to click "Accept" in the connection window.
pub const OPTION_REQUIRE_CLICK_AFTER_PASSWORD: &str = "require-click-after-password";

fn hard_settings() -> HashMap<String, String> {
    to_map(&[
        ("conn-type", "incoming"),
        ("disable-settings", "Y"),
        ("disable-ab", "Y"),
        ("disable-account", "Y"),
        (OPTION_REQUIRE_CLICK_AFTER_PASSWORD, "Y"),
    ])
}

fn overwrite_settings() -> HashMap<String, String> {
    to_map(&[
        (keys::OPTION_CUSTOM_RENDEZVOUS_SERVER, RENDEZVOUS_SERVER),
        (keys::OPTION_RELAY_SERVER, RENDEZVOUS_SERVER),
        (keys::OPTION_KEY, SERVER_PUBLIC_KEY),
        // OSS rustdesk-server (hbbs/hbbr) does not support desktop WebSocket registration;
        // use native TCP/UDP 21115-21117 directly.
        (keys::OPTION_ALLOW_WEBSOCKET, "N"),
        (keys::OPTION_VERIFICATION_METHOD, "use-temporary-password"),
        // "both" keeps the accept window; "password" would hide it and "click" would skip
        // the password. The login flow then requires both (see `require_click_after_password`).
        (keys::OPTION_APPROVE_MODE, "both"),
        // Auto-update would replace this build with stock RustDesk.
        (keys::OPTION_ALLOW_AUTO_UPDATE, "N"),
        (keys::OPTION_ENABLE_LAN_DISCOVERY, "N"),
        (keys::OPTION_DIRECT_SERVER, "N"),
        (keys::OPTION_ALLOW_REMOTE_CONFIG_MODIFICATION, "N"),
        (keys::OPTION_ENABLE_TRUSTED_DEVICES, "N"),
    ])
}

fn builtin_settings() -> HashMap<String, String> {
    to_map(&[
        (keys::OPTION_HIDE_HELP_CARDS, "Y"),
        (keys::OPTION_HIDE_STOP_SERVICE, "Y"),
        (keys::OPTION_HIDE_SECURITY_SETTINGS, "Y"),
        (keys::OPTION_HIDE_NETWORK_SETTINGS, "Y"),
        (keys::OPTION_HIDE_SERVER_SETTINGS, "Y"),
        (keys::OPTION_HIDE_PROXY_SETTINGS, "Y"),
        (keys::OPTION_HIDE_WEBSOCKET_SETTINGS, "Y"),
        (keys::OPTION_DISABLE_CHANGE_ID, "Y"),
        (keys::OPTION_DISABLE_CHANGE_PERMANENT_PASSWORD, "Y"),
        (keys::OPTION_DISABLE_UNLOCK_PIN, "Y"),
    ])
}

fn to_map(pairs: &[(&str, &str)]) -> HashMap<String, String> {
    pairs
        .iter()
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect()
}

pub fn apply() {
    *config::APP_NAME.write().unwrap() = APP_NAME.to_owned();
    config::HARD_SETTINGS.write().unwrap().extend(hard_settings());
    config::OVERWRITE_SETTINGS
        .write()
        .unwrap()
        .extend(overwrite_settings());
    config::BUILTIN_SETTINGS
        .write()
        .unwrap()
        .extend(builtin_settings());
}

pub fn require_click_after_password() -> bool {
    config::HARD_SETTINGS
        .read()
        .unwrap()
        .get(OPTION_REQUIRE_CLICK_AFTER_PASSWORD)
        .map_or(false, |v| v == "Y")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn apply_locks_client_to_databanx_server_in_incoming_only_mode() {
        apply();
        assert_eq!(*config::APP_NAME.read().unwrap(), APP_NAME);
        assert!(config::is_incoming_only());
        assert!(config::is_disable_settings());
        assert!(require_click_after_password());
        assert_eq!(
            config::Config::get_option(keys::OPTION_CUSTOM_RENDEZVOUS_SERVER),
            RENDEZVOUS_SERVER
        );
        assert_eq!(
            config::Config::get_option(keys::OPTION_KEY),
            SERVER_PUBLIC_KEY
        );
        assert!(!config::use_ws());
        assert_eq!(
            config::Config::get_option(keys::OPTION_APPROVE_MODE),
            "both"
        );
        assert_eq!(
            config::Config::get_option(keys::OPTION_ALLOW_AUTO_UPDATE),
            "N"
        );
    }

    #[test]
    fn app_name_has_no_spaces_because_windows_service_commands_use_it_unquoted() {
        assert!(!APP_NAME.contains(' '));
    }
}
