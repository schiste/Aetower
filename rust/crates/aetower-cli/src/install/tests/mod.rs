use super::*;
use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt, symlink};
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::thread;

struct Fixture {
    root: PathBuf,
    bin: PathBuf,
    exe: PathBuf,
    link: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let root = std::env::temp_dir().join(format!(
            "aetower-link-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed),
        ));
        fs::DirBuilder::new().mode(0o700).create(&root).unwrap();
        let bin = root.join("bin");
        fs::create_dir(&bin).unwrap();
        let exe = root.join("bundled helper");
        fs::write(&exe, "fixture").unwrap();
        fs::set_permissions(&exe, fs::Permissions::from_mode(0o700)).unwrap();
        Self {
            link: bin.join(LINK_NAME),
            root,
            bin,
            exe,
        }
    }

    fn update(&self, action: Action) -> Result<String, String> {
        manage(&self.bin, &self.exe, action)
    }

    fn assert_preserved(&self) {
        let before = self.link.symlink_metadata().unwrap();
        for action in [Action::Install, Action::Uninstall] {
            self.update(action).unwrap_err();
            let after = self.link.symlink_metadata().unwrap();
            assert_eq!((after.dev(), after.ino()), (before.dev(), before.ino()));
        }
    }

    fn inspected(&self) -> (File, LinkIdentity) {
        let parent = File::open(&self.bin).unwrap();
        let expected = LinkIdentity::read(&parent).unwrap().unwrap();
        (parent, expected)
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        fs::remove_dir_all(&self.root).unwrap();
    }
}

#[test]
fn creates_only_when_absent_and_reuses_the_link_after_a_bundle_update() {
    let f = Fixture::new();
    fs::remove_dir(&f.bin).unwrap();
    assert!(
        f.update(Action::Uninstall)
            .unwrap()
            .starts_with("not installed")
    );
    assert!(!f.bin.exists());
    assert!(f.update(Action::Install).unwrap().starts_with("installed:"));
    let inode = f.link.symlink_metadata().unwrap().ino();
    assert_eq!(
        f.link.canonicalize().unwrap(),
        f.exe.canonicalize().unwrap()
    );
    let replacement = f.root.join("replacement");
    fs::copy(&f.exe, &replacement).unwrap();
    fs::rename(replacement, &f.exe).unwrap();
    assert!(
        f.update(Action::Install)
            .unwrap()
            .starts_with("already installed:")
    );
    assert_eq!(f.link.symlink_metadata().unwrap().ino(), inode);
    assert!(f.update(Action::Uninstall).unwrap().starts_with("removed "));
    assert!(f.exe.is_file());
    assert_eq!(fs::read_dir(&f.bin).unwrap().count(), 0);
    assert!(
        f.update(Action::Uninstall)
            .unwrap()
            .starts_with("not installed")
    );
}

#[test]
fn accepts_direct_relative_targets_but_not_another_symlink() {
    let f = Fixture::new();
    symlink("../bundled helper", &f.link).unwrap();
    f.update(Action::Install).unwrap();
    assert_eq!(
        fs::read_link(&f.link).unwrap(),
        Path::new("../bundled helper")
    );
    f.update(Action::Uninstall).unwrap();
    let alias = f.root.join("alias");
    symlink(&f.exe, &alias).unwrap();
    symlink(alias, &f.link).unwrap();
    f.assert_preserved();
}

#[test]
fn both_commands_refuse_regular_files_directories_and_self() {
    let f = Fixture::new();
    fs::write(&f.link, "another program").unwrap();
    f.assert_preserved();
    assert_eq!(fs::read_to_string(&f.link).unwrap(), "another program");
    fs::remove_file(&f.link).unwrap();
    fs::create_dir(&f.link).unwrap();
    f.assert_preserved();
    fs::remove_dir(&f.link).unwrap();
    for action in [Action::Install, Action::Uninstall] {
        assert!(manage(&f.bin, &f.link, action).is_err());
    }
    symlink(LINK_NAME, &f.link).unwrap();
    f.assert_preserved();
}

#[test]
fn foreign_dangling_and_unresolvable_targets_stay_put() {
    let f = Fixture::new();
    let other = f.root.join("other");
    fs::copy(&f.exe, &other).unwrap();
    symlink(&other, &f.link).unwrap();
    f.assert_preserved();
    fs::remove_file(&other).unwrap();
    f.assert_preserved();
    let error = f.update(Action::Install).unwrap_err();
    assert!(error.contains("review") && error.contains("move"));
    assert_eq!(fs::read_link(&f.link).unwrap(), other);
    fs::create_dir(&other).unwrap();
    f.assert_preserved();
    fs::remove_file(&f.link).unwrap();
    symlink(&f.exe, &f.link).unwrap();
    fs::remove_file(&f.exe).unwrap();
    f.assert_preserved();
}

#[test]
fn unreadable_helper_and_alternate_hard_link_cannot_prove_ownership() {
    let f = Fixture::new();
    let other = f.root.join("unrelated name");
    fs::hard_link(&f.exe, &other).unwrap();
    symlink(other, &f.link).unwrap();
    f.assert_preserved();
    fs::remove_file(&f.link).unwrap();
    symlink(&f.exe, &f.link).unwrap();
    fs::set_permissions(&f.exe, fs::Permissions::from_mode(0o100)).unwrap();
    f.assert_preserved();
}

#[test]
fn read_only_directory_locks_exclude_an_independent_open_until_drop() {
    let f = Fixture::new();
    let open = || File::from(at::open(&f.bin, directory_flags(), Mode::empty()).unwrap());
    let first = open();
    let other = open();
    first.lock().unwrap();
    assert!(matches!(
        other.try_lock(),
        Err(fs::TryLockError::WouldBlock)
    ));
    drop(first);
    other.try_lock().unwrap();
}

#[test]
fn simultaneous_installs_create_one_link_without_clobbering_a_competitor() {
    let f = Fixture::new();
    let contenders = std::sync::Barrier::new(8);
    let installed = thread::scope(|scope| {
        let jobs: Vec<_> = (0..8)
            .map(|_| {
                scope.spawn(|| {
                    contenders.wait();
                    f.update(Action::Install).unwrap()
                })
            })
            .collect();
        jobs.into_iter()
            .map(|job| job.join().unwrap())
            .filter(|status| status.starts_with("installed:"))
            .count()
    });
    assert_eq!(installed, 1);
    let rival = f.root.join("rival");
    fs::copy(&f.exe, &rival).unwrap();
    assert!(manage(&f.bin, &rival, Action::Install).is_err());
    assert_eq!(
        f.link.canonicalize().unwrap(),
        f.exe.canonicalize().unwrap()
    );
}

#[test]
fn same_target_different_inode_is_restored_after_a_swap_before_claim() {
    let f = Fixture::new();
    f.update(Action::Install).unwrap();
    let (parent, expected) = f.inspected();
    fs::rename(&f.link, f.root.join("original")).unwrap();
    symlink(&f.exe, &f.link).unwrap();
    let rival = f.link.symlink_metadata().unwrap().ino();
    let claim = Claim::take(&parent).unwrap();
    claim.finish(&expected, &f.link).unwrap_err();
    assert_eq!(f.link.symlink_metadata().unwrap().ino(), rival);
    assert_eq!(fs::read_dir(&f.bin).unwrap().count(), 1);
}

#[test]
fn matching_inode_alone_cannot_authorize_different_target_bytes() {
    let f = Fixture::new();
    symlink("../bundled helper", &f.link).unwrap();
    let (parent, mut expected) = f.inspected();
    expected.target = OsString::from(".././bundled helper");
    Claim::take(&parent)
        .unwrap()
        .finish(&expected, &f.link)
        .unwrap_err();
    assert_eq!(
        fs::read_link(&f.link).unwrap().as_os_str(),
        "../bundled helper"
    );
}

#[test]
fn failed_restore_keeps_both_the_new_winner_and_the_recovery_file() {
    let f = Fixture::new();
    f.update(Action::Install).unwrap();
    let (parent, expected) = f.inspected();
    fs::remove_file(&f.link).unwrap();
    fs::write(&f.link, "arrived before claim").unwrap();
    let claim = Claim::take(&parent).unwrap();
    let recovery = f.bin.join(&claim.name).join(LINK_NAME);
    assert_eq!(
        recovery.parent().unwrap().metadata().unwrap().mode() & 0o777,
        0o700
    );
    fs::write(&f.link, "arrived after claim").unwrap();
    let message = claim.finish(&expected, &f.link).unwrap_err();
    assert!(message.contains(&recovery.display().to_string()));
    assert_eq!(
        fs::read_to_string(&recovery).unwrap(),
        "arrived before claim"
    );
    assert_eq!(fs::read_to_string(&f.link).unwrap(), "arrived after claim");
}

#[test]
fn removal_is_confined_to_the_staged_owned_entry() {
    let f = Fixture::new();
    f.update(Action::Install).unwrap();
    let (parent, expected) = f.inspected();
    let claim = Claim::take(&parent).unwrap();
    fs::write(&f.link, "unrelated replacement").unwrap();
    claim.finish(&expected, &f.link).unwrap();
    assert_eq!(
        fs::read_to_string(&f.link).unwrap(),
        "unrelated replacement"
    );
    assert_eq!(fs::read_dir(&f.bin).unwrap().count(), 1);
}
