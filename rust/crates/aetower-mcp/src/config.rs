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

// Resolve each optional ledger on demand. A caller can change the diagnostic
// input between scans, and the platform defaults remain additional sources.
pub(crate) fn filesystem_event_ledger() -> Option<PathBuf> {
    configured_path(
        env::var("AETOWER_STORAGE_FILESYSTEM_EVENT_LEDGER")
            .ok()?
            .into(),
    )
}

pub(crate) fn writer_ledger() -> Option<PathBuf> {
    configured_path(env::var("AETOWER_STORAGE_WRITER_LEDGER").ok()?.into())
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
}
