use aetower_telemetry::OtlpConfig;
use std::env::{self, VarError};

type Key = &'static str;

fn value(key: Key) -> Result<Option<String>, Key> {
    match env::var(key) {
        Ok(value) => Ok(Some(value)),
        Err(VarError::NotPresent) => Ok(None),
        Err(VarError::NotUnicode(_)) => Err(key),
    }
}

fn flag(key: Key, value: &str) -> Result<bool, Key> {
    match value {
        "1" | "true" | "TRUE" | "yes" | "YES" => Ok(true),
        "0" | "false" | "FALSE" | "no" | "NO" => Ok(false),
        _ => Err(key),
    }
}

pub(crate) fn telemetry_interval(seconds: u32) -> u32 {
    seconds.max(5)
}

pub(crate) fn telemetry() -> Result<OtlpConfig, Key> {
    parse_telemetry(value)
}

fn parse_telemetry(read: impl Fn(Key) -> Result<Option<String>, Key>) -> Result<OtlpConfig, Key> {
    let mut config = OtlpConfig::default();
    const ENDPOINT: Key = "AETOWER_OTLP_ENDPOINT";
    const INTERVAL: Key = "AETOWER_OTLP_INTERVAL_SECS";
    const ENABLED: Key = "AETOWER_OTLP_ENABLED";
    if let Some(endpoint) = read(ENDPOINT)? {
        let url = url::Url::parse(&endpoint).map_err(|_| ENDPOINT)?;
        if !matches!(url.scheme(), "http" | "https") || !url.has_host() {
            return Err(ENDPOINT);
        }
        config.endpoint = endpoint;
    }
    if let Some(interval) = read(INTERVAL)? {
        config.export_interval_secs =
            telemetry_interval(interval.parse::<u32>().map_err(|_| INTERVAL)?);
    }
    if let Some(enabled) = read(ENABLED)? {
        config.enabled = flag(ENABLED, &enabled)?;
    }
    Ok(config)
}

pub(crate) struct AdapterConfig {
    pub chromium_endpoint: Option<String>,
    pub docker_socket: String,
    pub helper_path: Option<String>,
    pub helper_enabled: bool,
    pub chau7_socket: Option<String>,
}

fn optional(key: Key) -> Option<String> {
    value(key)
        .unwrap_or_else(|_| {
            eprintln!("Invalid text in {key}, ignoring setting");
            None
        })
        .filter(|s| !s.trim().is_empty())
}

pub(crate) fn adapters() -> AdapterConfig {
    const HELPER: Key = "AETOWER_PRIVILEGED_HELPER_ENABLED";
    let helper_enabled = optional(HELPER).is_some_and(|s| {
        flag(HELPER, &s).unwrap_or_else(|key| {
            eprintln!("Invalid boolean in {key}, helper disabled");
            false
        })
    });
    AdapterConfig {
        chromium_endpoint: optional("AETOWER_CHROMIUM_ENDPOINT"),
        docker_socket: optional("AETOWER_DOCKER_SOCKET")
            .unwrap_or_else(|| "/var/run/docker.sock".to_owned()),
        helper_path: optional("AETOWER_PRIVILEGED_HELPER"),
        helper_enabled,
        chau7_socket: optional("AETOWER_CHAU7_SOCKET"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_bad_settings_without_echoing_values() {
        for (key, raw) in [
            ("AETOWER_OTLP_ENDPOINT", "file:///tmp"),
            ("AETOWER_OTLP_INTERVAL_SECS", "30s"),
            ("AETOWER_OTLP_INTERVAL_SECS", "-1"),
            ("AETOWER_OTLP_ENABLED", "probably"),
        ] {
            let result = parse_telemetry(|name| Ok((name == key).then(|| raw.to_owned())));
            assert_eq!(result.unwrap_err(), key);
        }
    }

    #[test]
    fn defaults_and_interval_floor_are_preserved() {
        let config = parse_telemetry(|_| Ok(None)).unwrap();
        assert_eq!(config.export_interval_secs, 30);
        assert!(!config.enabled);
        let config = parse_telemetry(|key| {
            Ok(match key {
                "AETOWER_OTLP_INTERVAL_SECS" => Some("1".into()),
                "AETOWER_OTLP_ENABLED" => Some("yes".into()),
                _ => None,
            })
        })
        .unwrap();
        assert_eq!(config.export_interval_secs, 5);
        assert!(config.enabled);
        assert_eq!(flag("test", "false"), Ok(false));
    }
}
