//! Manage the PATH entry without replacing files owned by another installer.
//! A direct link to this helper remains valid across in-place app updates.

use std::{
    ffi::OsString,
    fs::{self, File},
    io,
    os::unix::{ffi::OsStringExt, fs::MetadataExt},
    path::Path,
    time::{SystemTime, UNIX_EPOCH},
};

use rustix::{
    fs::{self as at, Access, AtFlags, FileType, Mode, OFlags, RenameFlags, Stat},
    io::Errno,
};

const LINK_DIR: &str = "/usr/local/bin";
const LINK_NAME: &str = "aetower";

enum Action {
    Install,
    Uninstall,
}

pub fn install() -> Result<String, String> {
    run(Action::Install)
}

pub fn uninstall() -> Result<String, String> {
    run(Action::Uninstall)
}

fn run(action: Action) -> Result<String, String> {
    let exe =
        std::env::current_exe().map_err(|error| format!("locate current executable: {error}"))?;
    manage(Path::new(LINK_DIR), &exe, action)
}

fn directory_flags() -> OFlags {
    OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC
}

fn readable_executable(exe: &Path) -> io::Result<Stat> {
    let stat = at::statat(at::CWD, exe, AtFlags::SYMLINK_NOFOLLOW)?;
    if !FileType::from_raw_mode(stat.st_mode).is_file()
        || stat.st_mode & 0o111 == 0
        || stat.st_mode & 0o444 == 0
    {
        return Err(io::Error::other("expected a readable executable file"));
    }
    at::accessat(at::CWD, exe, Access::READ_OK, AtFlags::empty())?;
    Ok(stat)
}

fn manage(bin: &Path, exe: &Path, action: Action) -> Result<String, String> {
    let link = bin.join(LINK_NAME);
    let path = link.display();
    let exe = exe
        .canonicalize()
        .map_err(|error| format!("resolve {}: {error}", exe.display()))?;
    if exe == link {
        return Err(format!("refusing to link {path} to itself"));
    }
    let executable =
        readable_executable(&exe).map_err(|error| format!("inspect {}: {error}", exe.display()))?;
    let absent = || Ok(format!("not installed ({path} absent)"));
    let report = |error: io::Error| {
        let mut message = format!("manage {path}: {error}");
        if error.kind() == io::ErrorKind::PermissionDenied {
            message.push_str(&format!(
                ". Ask an administrator to review permissions on {}.",
                bin.display()
            ));
        }
        message
    };
    if matches!(action, Action::Install) {
        fs::create_dir_all(bin).map_err(report)?;
    }
    let parent = match at::open(bin, directory_flags(), Mode::empty()) {
        Ok(fd) => File::from(fd),
        Err(Errno::NOENT) if matches!(action, Action::Uninstall) => return absent(),
        Err(error) => return Err(report(error.into())),
    };
    // Coordinate other CLI invocations, including while the public name is
    // vacant during a claim. Nonparticipants are handled by no-replace moves.
    parent.lock().map_err(report)?;
    let conflict = |reason| {
        format!(
            "{path}: {reason}. Left untouched. Please review the entry and move it aside manually if appropriate."
        )
    };
    let existing = LinkIdentity::read(&parent).map_err(|error| conflict(error.to_string()))?;
    let Some(existing) = existing else {
        if matches!(action, Action::Uninstall) {
            return absent();
        }
        at::symlinkat(&exe, &parent, LINK_NAME).map_err(|error| report(error.into()))?;
        return Ok(format!("installed: {path} → {}", exe.display()));
    };

    let target = bin.join(&existing.target);
    // Check both the direct entry under the locked parent and the resolved
    // pathname. Neither an indirect link nor a different hard link qualifies.
    if !at::statat(
        &parent,
        existing.target.as_os_str(),
        AtFlags::SYMLINK_NOFOLLOW,
    )
    .is_ok_and(|stat| same_entry(&stat, &executable))
        || !target.canonicalize().is_ok_and(|resolved| resolved == exe)
    {
        return Err(conflict(
            "not a direct, live link to this executable".to_owned(),
        ));
    }
    match action {
        Action::Install => Ok(format!("already installed: {path} → {}", exe.display())),
        Action::Uninstall => Claim::take(&parent)
            .map_err(report)?
            .finish(&existing, &link),
    }
}

struct LinkIdentity {
    stat: Stat,
    target: OsString,
}

impl LinkIdentity {
    fn read(dir: &File) -> io::Result<Option<Self>> {
        let stat = match at::statat(dir, LINK_NAME, AtFlags::SYMLINK_NOFOLLOW) {
            Ok(stat) => stat,
            Err(Errno::NOENT) => return Ok(None),
            Err(error) => return Err(error.into()),
        };
        if !FileType::from_raw_mode(stat.st_mode).is_symlink() {
            return Err(io::Error::other("not a symlink"));
        }
        let target = at::readlinkat(dir, LINK_NAME, Vec::new())?;
        Ok(Some(Self {
            stat,
            target: OsString::from_vec(target.into_bytes()),
        }))
    }

    fn matches(&self, other: &Self) -> bool {
        same_entry(&self.stat, &other.stat) && self.target == other.target
    }
}

fn same_entry(left: &Stat, right: &Stat) -> bool {
    left.st_dev == right.st_dev && left.st_ino == right.st_ino
}

/// Only the claimed entry inside this private directory can be unlinked.
/// Moving a relative link changes its resolution, so compare raw target bytes.
struct Claim<'a> {
    parent: &'a File,
    private: File,
    name: String,
}

impl<'a> Claim<'a> {
    fn take(parent: &'a File) -> io::Result<Self> {
        let nonce = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos();
        let name = format!(".aetower-{}-{nonce:x}", std::process::id());
        at::mkdirat(parent, &name, Mode::RWXU)?;
        let private = File::from(at::openat(parent, &name, directory_flags(), Mode::empty())?);
        let meta = private.metadata()?;
        if meta.uid() != rustix::process::geteuid().as_raw() || meta.mode() & 0o777 != 0o700 {
            return Err(io::Error::other("unsafe staging directory"));
        }
        let claim = Self {
            parent,
            private,
            name,
        };
        at::renameat_with(
            parent,
            LINK_NAME,
            &claim.private,
            LINK_NAME,
            RenameFlags::NOREPLACE,
        )?;
        Ok(claim)
    }

    fn finish(self, expected: &LinkIdentity, link: &Path) -> Result<String, String> {
        let removal = match LinkIdentity::read(&self.private) {
            Ok(Some(actual)) if actual.matches(expected) => {
                at::unlinkat(&self.private, LINK_NAME, AtFlags::empty()).map_err(io::Error::from)
            }
            Err(error) => Err(error),
            _ => Err(io::Error::other("entry changed during uninstall")),
        };
        let path = link.display();
        let Err(error) = removal else {
            return Ok(format!("removed {path}"));
        };

        // Never displace a new winner, even to restore an unrelated entry.
        if let Err(restore) = at::renameat_with(
            &self.private,
            LINK_NAME,
            self.parent,
            LINK_NAME,
            RenameFlags::NOREPLACE,
        ) {
            let recovery = link.with_file_name(&self.name).join(LINK_NAME);
            return Err(format!(
                "cannot remove {path}: {error}. Restore failed: {restore}. Recover the saved entry at {}.",
                recovery.display()
            ));
        }
        Err(format!("cannot remove {path}: {error}. Entry restored."))
    }
}

impl Drop for Claim<'_> {
    fn drop(&mut self) {
        if let Ok(actual) = at::statat(self.parent, &self.name, AtFlags::SYMLINK_NOFOLLOW)
            && let Ok(expected) = at::fstat(&self.private)
            && same_entry(&actual, &expected)
        {
            // REMOVEDIR cannot remove a nonempty directory containing a recovery file.
            let _ = at::unlinkat(self.parent, &self.name, AtFlags::REMOVEDIR);
        }
    }
}

#[cfg(test)]
mod tests;
