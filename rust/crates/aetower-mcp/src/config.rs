use std::{env, ffi::OsString, path::PathBuf};

fn configured_path(value: OsString) -> Option<PathBuf> {
    if value.to_str().is_some_and(|text| text.trim().is_empty()) {
        return None;
    }
    Some(PathBuf::from(value))
}

pub(crate) fn socket_override() -> Option<PathBuf> {
    env::var_os("AETOWER_MCP_SOCKET_PATH").and_then(configured_path)
}

#[cfg(test)]
thread_local! {
    pub(crate) static TEST_EVENT_LEDGER: std::cell::RefCell<Option<PathBuf>> = const { std::cell::RefCell::new(None) };
}

// Resolve each optional ledger on demand. A caller can change the diagnostic
// input between scans, and the platform defaults remain additional sources.
pub(crate) fn filesystem_event_ledger() -> Option<PathBuf> {
    #[cfg(test)]
    if let Some(path) = TEST_EVENT_LEDGER.with_borrow(Clone::clone) {
        return Some(path);
    }
    configured_path(
        env::var("AETOWER_STORAGE_FILESYSTEM_EVENT_LEDGER")
            .ok()?
            .into(),
    )
}

pub(crate) fn writer_ledger() -> Option<PathBuf> {
    configured_path(env::var("AETOWER_STORAGE_WRITER_LEDGER").ok()?.into())
}

pub(crate) fn launchd_directories() -> impl Iterator<Item = (&'static str, PathBuf)> {
    launchd_paths(env::var_os("HOME").map(PathBuf::from))
}

fn launchd_paths(home: Option<PathBuf>) -> impl Iterator<Item = (&'static str, PathBuf)> {
    // Missing or root HOME must not reclassify /Library/LaunchAgents as user entries.
    let user = home
        .filter(|home| home.is_absolute() && home.parent().is_some())
        .map(|home| ("user-launch-agent", home.join("Library/LaunchAgents")));
    [
        ("launch-agent", PathBuf::from("/Library/LaunchAgents")),
        ("launch-daemon", PathBuf::from("/Library/LaunchDaemons")),
    ]
    .into_iter()
    .chain(user)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::ffi::OsStringExt;

    #[test]
    fn ignores_blank_paths_but_preserves_supplied_filenames() {
        for value in ["", " \t"] {
            assert_eq!(configured_path(value.into()), None);
        }
        let filename = " ledger name ";
        assert_eq!(
            configured_path(filename.into()),
            Some(PathBuf::from(filename))
        );
    }

    #[test]
    fn socket_paths_need_not_be_unicode() {
        let name = OsString::from_vec(vec![b'/', 0xff]);
        assert_eq!(configured_path(name.clone()), Some(PathBuf::from(name)));
    }

    #[test]
    fn only_a_valid_home_adds_a_user_launch_agent_directory() {
        for home in [None, Some(""), Some("/"), Some("relative")] {
            assert_eq!(launchd_paths(home.map(PathBuf::from)).count(), 2);
        }
        assert_eq!(
            launchd_paths(Some("/Users/test".into())).nth(2),
            Some((
                "user-launch-agent",
                "/Users/test/Library/LaunchAgents".into()
            ))
        );
    }
}
