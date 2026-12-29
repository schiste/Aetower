//! First-match built-in artifact rules. Classification supplies evidence;
//! cleanup eligibility is determined separately by the guardrails.

use super::*;

#[cfg(test)]
mod tests;

struct Facts<'a> {
    name: &'a str,
    parent_name: &'a str,
    path_lower: &'a str,
    metadata: &'a fs::Metadata,
    now_millis: u64,
}

pub(super) fn builtin(
    path: &Path,
    name: &str,
    metadata: &fs::Metadata,
    now_millis: u64,
) -> Option<ArtifactRule> {
    let mut path_lower = path.display().to_string();
    path_lower.make_ascii_lowercase();
    let facts = Facts {
        name,
        parent_name: path
            .parent()
            .and_then(Path::file_name)
            .and_then(|name| name.to_str())
            .unwrap_or_default(),
        path_lower: &path_lower,
        metadata,
        now_millis,
    };

    if let Some(rule) = facts.sensitive_storage() {
        return Some(rule);
    }
    if metadata.is_file() {
        return facts.regular_file();
    }
    if !metadata.is_dir() {
        return None;
    }

    facts
        .developer_directory()
        .or_else(|| facts.package_cache())
        .or_else(|| facts.app_data())
        .or_else(|| facts.app_cache())
        .or_else(|| facts.named_directory())
}

impl Facts<'_> {
    fn sensitive_storage(&self) -> Option<ArtifactRule> {
        // Nonempty special files in these locations also need review.
        if !self.metadata.is_dir() && self.metadata.len() == 0 {
            return None;
        }
        if is_ai_session_storage_path(self.path_lower) {
            return Some(rule(
                "ai-session-data",
                "review",
                "risky",
                "AI agent session or local transcript storage.",
                "Review or archive before deleting; sessions can contain prompts, generated code, credentials, and recovery context.",
            ));
        }
        if is_offline_media_storage_path(self.path_lower) {
            return Some(rule(
                "offline-media",
                "review",
                "risky",
                "Offline media downloads or app-managed media storage.",
                "Remove downloads from the owning app after confirming they can be re-downloaded.",
            ));
        }
        None
    }

    fn regular_file(&self) -> Option<ArtifactRule> {
        if let Some(rule) = self.named_file() {
            return Some(rule);
        }
        if self.metadata.len() < MIN_ITEM_BYTES {
            return None;
        }
        self.media_file().or_else(|| self.other_file())
    }

    fn named_file(&self) -> Option<ArtifactRule> {
        if self.name.ends_with(".log") {
            return Some(rule(
                "log-file",
                "safe",
                "safe",
                "Development log file.",
                "Safe to review and rotate when no current task depends on it.",
            ));
        }
        if is_app_preferences_path(self.path_lower, self.name) {
            return Some(rule(
                "app-preferences",
                "review",
                "risky",
                "Application preference plist.",
                "Review only as part of an app uninstall; preferences can hold settings, license state, or account hints.",
            ));
        }
        if is_app_receipt_path(self.path_lower, self.name) {
            return Some(app_receipt());
        }
        if is_launch_item_path(self.path_lower) {
            return Some(rule(
                "app-launch-item",
                "review",
                "risky",
                "App launch agent or daemon.",
                "Review launch items alongside their owning app before disabling or deleting anything.",
            ));
        }
        if is_download_archive_path(self.path_lower, self.name) {
            return Some(rule(
                "download-archive",
                "review",
                "risky",
                "Downloaded installer or archive file.",
                "Review whether this download is superseded or re-downloadable before deleting.",
            ));
        }
        if is_release_artifact_file(self.name) {
            return Some(rule(
                "release-artifact",
                "review",
                "risky",
                "Potential local release artifact.",
                "Review provenance and whether a newer signed/notarized artifact supersedes it before deleting.",
            ));
        }
        None
    }

    fn media_file(&self) -> Option<ArtifactRule> {
        if is_similarity_image_path(Path::new(self.name)) {
            return Some(rule(
                "image-file",
                "review",
                "",
                "Image file retained for visual-similarity review.",
                "Review similar images side by side; Aetower does not classify image similarity as safe cleanup.",
            ));
        }
        if is_similarity_text_path(Path::new(self.name)) {
            return Some(rule(
                "text-file",
                "review",
                "",
                "Text-like file retained for semantic-similarity review.",
                "Review near-identical text, code, markdown, or logs side by side; Aetower does not classify text similarity as safe cleanup.",
            ));
        }
        if is_similarity_document_path(Path::new(self.name)) {
            return Some(rule(
                "document-file",
                "review",
                "",
                "Document retained for extracted-text similarity review.",
                "Review near-identical PDF or Office documents side by side; Aetower extracts text for comparison and does not classify document similarity as safe cleanup.",
            ));
        }
        if is_similarity_video_path(Path::new(self.name)) {
            return Some(rule(
                "video-file",
                "review",
                "",
                "Video retained for cheap similarity review.",
                "Review near-identical videos side by side; Aetower compares container metadata and sampled media bytes without decoding the whole file.",
            ));
        }
        None
    }

    fn other_file(&self) -> Option<ArtifactRule> {
        if file_access_age_days(self.metadata, self.now_millis)
            .is_some_and(|days| days >= COLD_AFTER_DAYS)
        {
            return Some(rule(
                "cold-file",
                "review",
                "risky",
                "File not accessed for more than a year.",
                "Reveal and inspect ownership before deleting; access time is useful evidence but not proof that the file is disposable.",
            ));
        }
        if is_colima_vm_path(self.path_lower) {
            return Some(colima_vm());
        }
        if self.metadata.len() >= LARGE_FILE_BYTES {
            return Some(rule(
                "large-file",
                "review",
                "risky",
                "Large standalone file.",
                "Reveal and inspect ownership before deleting; Aetower cannot prove whether this is source data, a local export, or a generated artifact.",
            ));
        }
        if is_similarity_binary_path(Path::new(self.name)) {
            return Some(rule(
                "binary-file",
                "review",
                "",
                "Binary retained for fuzzy similarity review.",
                "Review binary artifacts side by side; fuzzy binary similarity is lower confidence and not safe cleanup proof.",
            ));
        }
        None
    }

    fn developer_directory(&self) -> Option<ArtifactRule> {
        let lower_name = self.name.to_ascii_lowercase();
        if lower_name.ends_with(".app") {
            return Some(rule(
                "macos-app-bundle",
                "review",
                "risky",
                "macOS application bundle.",
                "Review app ownership and related support data before uninstalling or moving to Trash.",
            ));
        }
        if lower_name.ends_with(".xcarchive") {
            return Some(rule(
                "xcode-archives",
                "review",
                "risky",
                "Xcode archive or release build product.",
                "Review before deleting because archives may be the only signed or notarized release copy.",
            ));
        }
        if lower_name.ends_with(".xcresult") {
            return Some(rule(
                "test-output",
                "safe",
                "safe",
                "Xcode result bundle.",
                "Safe to remove after test review or export; rerun tests to regenerate.",
            ));
        }
        if is_trash_directory(self.path_lower, self.name) {
            return Some(rule(
                "trash",
                "review",
                "safe",
                "macOS Trash contents already staged for deletion.",
                "Empty the Trash from Finder to reclaim this space; Finder owns Trash lifecycle.",
            ));
        }
        if is_colima_vm_path(self.path_lower) {
            return Some(colima_vm());
        }
        if is_docker_vm_path(self.path_lower) {
            return Some(rule(
                "docker-vm",
                "review",
                "expensive",
                "Docker Desktop VM disk storage (images, containers, volumes).",
                "Reclaim through Docker (`docker system prune`) after reviewing `docker system df`; never delete VM files directly.",
            ));
        }
        if is_docker_storage_path(self.path_lower, self.name) {
            return Some(rule(
                "docker-storage",
                "review",
                "expensive",
                "Docker image, layer, build cache, container, or volume storage.",
                "Use Docker cleanup tools when containers are idle; refetching images and rebuilding layers can be expensive.",
            ));
        }
        if self.path_lower.contains("/developer/coresimulator/caches") {
            return Some(rule(
                "simulator-cache",
                "safe",
                "safe",
                "CoreSimulator cache storage.",
                "Usually safe to remove when Simulator and Xcode are quit; CoreSimulator recreates caches on demand.",
            ));
        }
        if self.path_lower.contains(" devicesupport/")
            || self.path_lower.ends_with(" devicesupport")
        {
            return Some(rule(
                "xcode-device-support",
                "review",
                "rebuildable",
                "Xcode device support symbols for a connected device version.",
                "Removable when the device/OS version is no longer used; Xcode regenerates symbols on the next device connection.",
            ));
        }
        if self.parent_name == "DerivedData" && !self.name.ends_with(".noindex") {
            return Some(rule(
                "xcode-derived-data",
                "safe",
                "safe",
                "Per-project Xcode DerivedData entry.",
                "Safe to remove when Xcode builds are idle; xcodebuild re-derives indexes and intermediates.",
            ));
        }
        if is_simulator_storage_path(self.path_lower, self.name) {
            return Some(rule(
                "xcode-simulator-runtime",
                "review",
                "expensive",
                "Xcode simulator/device support storage.",
                "Review in Xcode or Simulator tooling; deleting can remove installed simulator apps, runtimes, or device support.",
            ));
        }
        None
    }

    fn package_cache(&self) -> Option<ArtifactRule> {
        match is_package_cache_path(self.path_lower, self.name, self.parent_name) {
            Some("npm-cache") => Some(rule(
                "npm-cache",
                "review",
                "expensive",
                "npm package cache.",
                "Review before deleting; package caches are refetchable but can make future installs slower.",
            )),
            Some("pnpm-store") => Some(rule(
                "pnpm-store",
                "review",
                "expensive",
                "pnpm content-addressable store.",
                "Review before deleting; pnpm can repopulate the store but future installs may require network access.",
            )),
            Some("yarn-cache") => Some(rule(
                "yarn-cache",
                "review",
                "expensive",
                "Yarn package cache.",
                "Review before deleting; Yarn caches are refetchable but can be intentionally checked in for offline installs.",
            )),
            _ => None,
        }
    }

    fn app_data(&self) -> Option<ArtifactRule> {
        if is_ios_backup_path(self.path_lower) {
            return Some(rule(
                "ios-backup",
                "review",
                "risky",
                "iPhone or iPad local backup.",
                "Use Finder device management or a deliberate backup policy before deleting local device backups.",
            ));
        }
        if is_mail_attachment_path(self.path_lower) {
            return Some(rule(
                "mail-attachments",
                "review",
                "risky",
                "Mail attachment storage.",
                "Review in Mail or Finder before deleting; attachments can be personal or business records.",
            ));
        }
        if is_message_attachment_path(self.path_lower) {
            return Some(rule(
                "message-attachments",
                "review",
                "risky",
                "Messages attachment storage.",
                "Review in Messages or Finder before deleting; attachments can be personal records.",
            ));
        }
        if is_snapshot_like_path(self.path_lower) {
            return Some(rule(
                "local-snapshot",
                "review",
                "expensive",
                "Local snapshot-like storage.",
                "Prefer macOS Time Machine/snapshot tooling instead of deleting snapshot folders manually.",
            ));
        }
        if is_app_container_path(self.path_lower) {
            return Some(rule(
                "app-container",
                "review",
                "risky",
                "App sandbox container or group container.",
                "Review as part of an app footprint; containers can hold user data and app state.",
            ));
        }
        if is_launch_item_path(self.path_lower) {
            return Some(rule(
                "app-launch-item",
                "review",
                "risky",
                "App launch agent or daemon area.",
                "Review launch items alongside their owning app before disabling or deleting anything.",
            ));
        }
        if is_app_receipt_path(self.path_lower, self.name) {
            return Some(app_receipt());
        }
        if is_app_support_path(self.path_lower) && !self.path_lower.contains("/mobilesync") {
            return Some(rule(
                "app-support-data",
                "review",
                "risky",
                "Application Support data.",
                "Review as part of an app footprint; support data can include databases, settings, and user content.",
            ));
        }
        None
    }

    fn app_cache(&self) -> Option<ArtifactRule> {
        if is_browser_cache_path(self.path_lower) {
            return Some(rule(
                "browser-cache",
                "review",
                "risky",
                "Browser cache storage that can sit next to session/profile state.",
                "Review only; clear caches from inside the browser rather than deleting profile-adjacent folders.",
            ));
        }
        if !is_app_cache_path(self.path_lower) {
            return None;
        }
        if self.name.eq_ignore_ascii_case("Homebrew") {
            return Some(rule(
                "homebrew-cache",
                "safe",
                "safe",
                "Homebrew download and bottle cache.",
                "Safe to prune with `brew cleanup`; Homebrew re-downloads bottles on demand.",
            ));
        }
        if self.name.eq_ignore_ascii_case("pip") {
            return Some(rule(
                "pip-cache",
                "safe",
                "rebuildable",
                "pip wheel and HTTP cache.",
                "Usually safe to remove when no install is running; pip repopulates the cache on the next install.",
            ));
        }
        if self.name.eq_ignore_ascii_case("go-build") {
            return Some(rule(
                "go-build-cache",
                "safe",
                "safe",
                "Go build cache.",
                "Safe to clear with `go clean -cache`; Go rebuilds the cache on the next compile.",
            ));
        }
        Some(rule(
            "app-cache",
            "safe",
            "rebuildable",
            "Application cache data.",
            "Apps rebuild their caches automatically; remove via Trash when the owning app is quit, expecting one slower relaunch.",
        ))
    }

    fn named_directory(&self) -> Option<ArtifactRule> {
        match self.name {
            "target" => Some(rule(
                "rust-build",
                "safe",
                "rebuildable",
                "Rust Cargo build output.",
                "Usually safe to remove after builds/tests are idle; Cargo will rebuild it.",
            )),
            ".build" => Some(rule(
                "swift-build",
                "safe",
                "rebuildable",
                "Swift Package Manager build output.",
                "Usually safe to remove after builds/tests are idle; SwiftPM will rebuild it.",
            )),
            "DerivedData" => Some(rule(
                "xcode-derived-data",
                "safe",
                "rebuildable",
                "Xcode DerivedData cache.",
                "Usually safe to remove when Xcode builds are idle; Xcode will recreate it.",
            )),
            "ModuleCache.noindex" => Some(rule(
                "xcode-module-cache",
                "safe",
                "rebuildable",
                "Xcode module cache.",
                "Usually safe to remove when Xcode builds are idle.",
            )),
            ".pytest_cache" | ".mypy_cache" | ".ruff_cache" | "__pycache__" => Some(rule(
                "python-cache",
                "safe",
                "rebuildable",
                "Python test/lint/import cache.",
                "Usually safe to remove; Python tools will recreate it.",
            )),
            ".turbo" | ".vite" | ".parcel-cache" => Some(rule(
                "frontend-cache",
                "safe",
                "rebuildable",
                "Frontend build cache.",
                "Usually safe to remove when frontend dev servers/builds are idle.",
            )),
            ".aethyme" | ".aetower-cache" | ".aeptus-cache" | "org.swift.swiftpm"
            | "com.apple.dt.Xcode" => Some(rule(
                "tool-cache",
                "safe",
                "rebuildable",
                "Developer tool cache.",
                "Usually safe to remove when the related toolchain is idle; tools will recreate it.",
            )),
            "coverage" => Some(rule(
                "coverage-output",
                "safe",
                "safe",
                "Test coverage output.",
                "Safe to remove if you do not need the local coverage report.",
            )),
            ".nyc_output" | "playwright-report" | "test-results" | "junit" => Some(rule(
                "test-output",
                "safe",
                "safe",
                "Local test output.",
                "Safe to remove after test results are reviewed or exported.",
            )),
            "tmp" | "temp" => Some(rule(
                "temporary-output",
                "review",
                "safe",
                "Local temporary output directory.",
                "Review before deleting because temporary folders can contain active run output.",
            )),
            "logs" => Some(rule(
                "logs",
                "safe",
                "safe",
                "Local logs directory.",
                "Safe to review and rotate once the relevant debugging session is over.",
            )),
            "node_modules" => Some(rule(
                "node-dependencies",
                "review",
                "expensive",
                "Node dependency install tree.",
                "Review before deleting; reinstalling may take time and requires package-manager access.",
            )),
            ".venv" | "venv" => Some(rule(
                "python-environment",
                "review",
                "expensive",
                "Python virtual environment.",
                "Review before deleting; recreate from dependency manifests if still needed.",
            )),
            "dist" | "build" => Some(rule(
                "build-output",
                "review",
                "risky",
                "Generic build output directory.",
                "Review before deleting because it may contain release artifacts.",
            )),
            "SourcePackages" => Some(rule(
                "xcode-source-packages",
                "review",
                "expensive",
                "Xcode resolved package cache.",
                "Review before deleting; Xcode can rebuild it but package resolution may take time.",
            )),
            "Archives" if self.path_lower.contains("/developer/xcode/archives") => Some(rule(
                "xcode-archives",
                "review",
                "risky",
                "Xcode archive folder.",
                "Review before deleting because archives can contain signed distribution builds.",
            )),
            "cache" if self.parent_name == ".next" => Some(rule(
                "next-cache",
                "safe",
                "rebuildable",
                "Next.js build cache.",
                "Usually safe to remove when frontend builds/dev servers are idle.",
            )),
            "caches" if self.parent_name == ".gradle" => Some(rule(
                "gradle-cache",
                "safe",
                "rebuildable",
                "Gradle dependency and build cache.",
                "Usually safe to remove when Gradle builds are idle; Gradle re-downloads dependencies on the next build.",
            )),
            "repository" if self.parent_name == ".m2" => Some(rule(
                "maven-repository",
                "review",
                "rebuildable",
                "Maven local artifact repository.",
                "Review before deleting; Maven refetches remote artifacts but locally installed ones would be lost.",
            )),
            "uv" if self.parent_name == ".cache" => Some(rule(
                "uv-cache",
                "safe",
                "rebuildable",
                "uv package cache.",
                "Usually safe to remove when no uv install is running; uv repopulates the cache on the next sync.",
            )),
            _ if self.parent_name == ".cache" => Some(rule(
                "tool-cache",
                "safe",
                "rebuildable",
                "Per-tool cache directory under ~/.cache.",
                "Usually safe to remove when the owning tool is idle; XDG-style caches are recreated on demand.",
            )),
            _ => None,
        }
    }
}

fn app_receipt() -> ArtifactRule {
    rule(
        "app-receipt",
        "review",
        "risky",
        "Application install receipt.",
        "Review only as part of an app uninstall; receipts help macOS and installers understand what was installed.",
    )
}

fn colima_vm() -> ArtifactRule {
    rule(
        "colima-vm",
        "review",
        "expensive",
        "Colima/Lima VM disk storage (images, containers, volumes).",
        "Use Docker cleanup tools inside Colima, or delete/recreate the Colima profile after backup; never Trash VM disk files directly.",
    )
}
