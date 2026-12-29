use super::*;
use std::os::unix::fs::symlink;

struct Fixture(PathBuf);

impl Fixture {
    fn new(label: &str) -> Self {
        let path = std::env::temp_dir().join(format!(
            "aetower-classifier-{label}-{}-{}",
            std::process::id(),
            storage_now_millis()
        ));
        fs::create_dir(&path).expect("create classifier fixture");
        Self(path)
    }

    fn file(&self, bytes: u64) -> fs::Metadata {
        let file = fs::File::create(self.0.join("sample")).expect("create sparse file");
        file.set_len(bytes).expect("size sparse file");
        file.metadata().expect("stat sparse file")
    }

    fn builtin(&self, path: &str, metadata: &fs::Metadata, now: u64, expected: (&str, &str, &str)) {
        let result = classify_artifact(&self.0.join(path), metadata, now)
            .unwrap_or_else(|| panic!("no artifact rule for {path}"));
        assert_eq!(
            (
                result.kind.as_ref(),
                result.safety.as_ref(),
                result.cleanup_tier.as_ref()
            ),
            expected,
            "{path}"
        );
        assert_eq!(result.taxonomy_source, "builtin");
        assert!(result.manifest_names.is_empty());
        assert!(result.rebuild_command.is_none());
        assert!(!result.reason.is_empty() && !result.recommendation.is_empty());
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

#[test]
fn plugin_precedes_sensitive_storage_and_preserves_metadata() {
    let fixture = Fixture::new("plugin");
    let config = fixture.0.join(".aetower");
    fs::create_dir(&config).expect("create configuration directory");
    fs::write(
        config.join("storage-taxonomy.json"),
        r#"{"rules":[{
            "id":"archive","name":"transcript.log","kind":"team-archive",
            "safety":"review","cleanup_tier":"expensive","semantic_category":"training",
            "reason":"Project archive","recommendation":"Keep a copy",
            "rebuild_command":"restore","estimated_rebuild_cost":"high",
            "estimated_rebuild_seconds":120,"cleanup_consequence":"Requires restore",
            "manifest_names":["archive.json"]
        }]}"#,
    )
    .expect("write taxonomy");
    let path = fixture.0.join(".codex/sessions/transcript.log");
    let matched = classify_artifact(&path, &fixture.file(16), 0).expect("plugin match");
    assert_eq!(matched.kind, "team-archive");
    assert_eq!(matched.taxonomy_source, "plugin");
    assert_eq!(matched.safety, "review");
    assert_eq!(matched.cleanup_tier, "expensive");
    assert_eq!(matched.reason, "Project archive");
    assert_eq!(matched.recommendation, "Keep a copy");
    assert_eq!(matched.semantic_category.as_deref(), Some("training"));
    assert_eq!(matched.rebuild_command.as_deref(), Some("restore"));
    assert_eq!(matched.estimated_rebuild_cost.as_deref(), Some("high"));
    assert_eq!(matched.estimated_rebuild_seconds, Some(120));
    assert_eq!(
        matched.cleanup_consequence.as_deref(),
        Some("Requires restore")
    );
    assert_eq!(matched.manifest_names, ["archive.json"]);
}

#[test]
fn sensitive_paths_precede_file_type_and_non_directories_stop() {
    let fixture = Fixture::new("sensitive");
    let link = fixture.0.join("link");
    symlink("missing", &link).expect("create dangling link");
    let metadata = fs::symlink_metadata(link).expect("stat link");
    fixture.builtin(
        "Library/Containers/com.apple.TV/.Codex/Sessions/file.log",
        &metadata,
        0,
        ("ai-session-data", "review", "risky"),
    );
    fixture.builtin(
        "Library/Containers/com.apple.TV/file.log",
        &metadata,
        0,
        ("offline-media", "review", "risky"),
    );
    let empty = fixture.file(0);
    fixture.builtin(
        ".codex/sessions/file.log",
        &empty,
        0,
        ("log-file", "safe", "safe"),
    );
    for (name, facts) in [
        ("target", &metadata),
        ("file.log", &metadata),
        ("target", &empty),
        ("empty.LOG", &empty),
        ("Tool.app", &empty),
    ] {
        assert!(
            classify_artifact(&fixture.0.join(name), facts, 0).is_none(),
            "{name}"
        );
    }
}

#[test]
fn named_files_win_before_size_age_and_similarity() {
    let fixture = Fixture::new("files");
    let large = fixture.file(LARGE_FILE_BYTES);
    for (path, kind, safety, tier) in [
        ("Library/LaunchAgents/task.log", "log-file", "safe", "safe"),
        (
            "Library/Preferences/demo.plist",
            "app-preferences",
            "review",
            "risky",
        ),
        (
            "Library/Receipts/demo.pkg",
            "app-receipt",
            "review",
            "risky",
        ),
        (
            "Library/LaunchAgents/demo.pkg",
            "app-launch-item",
            "review",
            "risky",
        ),
        ("Downloads/demo.dmg", "download-archive", "review", "risky"),
        ("demo.dmg", "release-artifact", "review", "risky"),
        ("demo.PNG", "image-file", "review", ""),
        ("demo.LOG", "text-file", "review", ""),
        ("demo.pdf", "document-file", "review", ""),
        ("demo.mp4", "video-file", "review", ""),
        (".colima/_lima/disk.bin", "cold-file", "review", "risky"),
    ] {
        fixture.builtin(path, &large, u64::MAX, (kind, safety, tier));
    }
    fixture.builtin(
        ".colima/_lima/disk.bin",
        &large,
        0,
        ("colima-vm", "review", "expensive"),
    );
    fixture.builtin("disk.bin", &large, 0, ("large-file", "review", "risky"));
    fixture.builtin(
        "disk.bin",
        &fixture.file(MIN_ITEM_BYTES),
        0,
        ("binary-file", "review", ""),
    );
    assert!(
        classify_artifact(
            &fixture.0.join("disk.bin"),
            &fixture.file(MIN_ITEM_BYTES - 1),
            0
        )
        .is_none()
    );
}

#[test]
fn directory_context_precedes_name_and_cache_fallbacks() {
    let fixture = Fixture::new("directories");
    let dir = fs::metadata(&fixture.0).expect("directory metadata");
    for (path, kind, safety, tier) in [
        (
            "Library/Caches/Example.APP",
            "macos-app-bundle",
            "review",
            "risky",
        ),
        (".colima/_lima/.Trash", "trash", "review", "safe"),
        ("DerivedData/.npm", "xcode-derived-data", "safe", "safe"),
        (
            "DerivedData/ModuleCache.noindex",
            "xcode-module-cache",
            "safe",
            "rebuildable",
        ),
        ("Library/Caches/.npm", "npm-cache", "review", "expensive"),
        (
            "Library/Caches/pnpm/target",
            "pnpm-store",
            "review",
            "expensive",
        ),
        (
            "Library/Caches/.yarn/cache",
            "yarn-cache",
            "review",
            "expensive",
        ),
        (
            "Library/Application Support/MobileSync/Backup/target",
            "ios-backup",
            "review",
            "risky",
        ),
        (
            "Library/Application Support/Google/Chrome/Cache",
            "app-support-data",
            "review",
            "risky",
        ),
        (
            "Library/Caches/com.apple.Safari/Homebrew",
            "browser-cache",
            "review",
            "risky",
        ),
        ("Library/Caches/target", "app-cache", "safe", "rebuildable"),
        (".cache/target", "rust-build", "safe", "rebuildable"),
        (".cache/uv", "uv-cache", "safe", "rebuildable"),
        (".cache/other", "tool-cache", "safe", "rebuildable"),
    ] {
        fixture.builtin(path, &dir, 0, (kind, safety, tier));
    }
    for name in ["DerivedData/Other.noindex", "Target", "reports"] {
        assert!(
            classify_artifact(&fixture.0.join(name), &dir, 0).is_none(),
            "{name}"
        );
    }
}
