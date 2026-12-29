//! Read ordinary string versions without a subprocess. Other inputs keep PlistBuddy.
use core_foundation_sys::{
    base::{CFGetTypeID, CFRange, CFRelease, CFTypeRef, kCFAllocatorDefault},
    data::CFDataCreate,
    dictionary::{CFDictionaryGetTypeID, CFDictionaryGetValue, CFDictionaryRef},
    propertylist::{CFPropertyListCreateWithData, kCFPropertyListImmutable},
    string::{
        CFStringCreateWithBytes, CFStringGetBytes, CFStringGetLength,
        CFStringGetMaximumSizeForEncoding, CFStringGetTypeID, CFStringRef, kCFStringEncodingUTF8,
    },
};
use std::{fs::File, io::Read, path::Path, ptr};

struct OwnedCf(CFTypeRef);
impl OwnedCf {
    /// # Safety
    /// `value` must be null or transfer one owned Core Foundation reference
    /// under the Create Rule. The caller must not release that reference.
    unsafe fn from_create(value: CFTypeRef) -> Option<Self> {
        if value.is_null() {
            None
        } else {
            Some(Self(value))
        }
    }
}
impl Drop for OwnedCf {
    fn drop(&mut self) {
        // SAFETY: from_create accepted a non-null +1 reference. This wrapper
        // cannot be copied and releases its reference exactly once.
        unsafe { CFRelease(self.0) };
    }
}

pub(super) fn read(bundle: &str) -> Option<String> {
    // Bound both I/O and conversion. Unusual files/types use the existing CLI.
    let mut bytes = Vec::new();
    File::open(Path::new(bundle).join("Contents/Info.plist"))
        .ok()?
        .take(1_048_577)
        .read_to_end(&mut bytes)
        .ok()?;
    if bytes.is_empty() || bytes.len() > 1_048_576 {
        return None;
    }
    // SAFETY: CFDataCreate copies exactly the initialized bytes of the live
    // slice. Its non-null result transfers one Create reference to data.
    let data = unsafe {
        OwnedCf::from_create(
            CFDataCreate(
                kCFAllocatorDefault,
                bytes.as_ptr(),
                bytes.len().try_into().ok()?,
            )
            .cast(),
        )
    }?;
    // SAFETY: data owns the CFData passed to this synchronous parser. Both
    // optional outputs may be null. The wrapper takes its new plist reference.
    let plist = unsafe {
        OwnedCf::from_create(CFPropertyListCreateWithData(
            kCFAllocatorDefault,
            data.0.cast(),
            kCFPropertyListImmutable,
            ptr::null_mut(),
            ptr::null_mut(),
        ))
    }?;
    // SAFETY: plist owns a live, non-null CF object. Type IDs can be
    // queried before downcasting to the dictionary API.
    if unsafe { CFGetTypeID(plist.0) != CFDictionaryGetTypeID() } {
        return None;
    }
    let key_bytes = b"CFBundleShortVersionString";
    // SAFETY: The static UTF-8 bytes cover the exact length passed to the
    // copying constructor. Its Create reference transfers to key.
    let key = unsafe {
        OwnedCf::from_create(
            CFStringCreateWithBytes(
                kCFAllocatorDefault,
                key_bytes.as_ptr(),
                key_bytes.len().try_into().ok()?,
                kCFStringEncodingUTF8,
                0,
            )
            .cast(),
        )
    }?;
    // SAFETY: plist was checked as a dictionary and key is a live CFString.
    // The returned value is borrowed from the immutable plist until it drops.
    let value = unsafe { CFDictionaryGetValue(plist.0 as CFDictionaryRef, key.0) };
    // SAFETY: Short-circuiting excludes null. Property list dictionaries
    // retain Core Foundation objects, so the borrowed type query is valid.
    if value.is_null() || unsafe { CFGetTypeID(value) != CFStringGetTypeID() } {
        return None;
    }
    let value = value as CFStringRef;
    // SAFETY: The type check established CFString, still retained by plist.
    let length = unsafe { CFStringGetLength(value) };
    if length <= 0 {
        return None;
    }
    // SAFETY: length counts UTF-16 code units as required by the sizing API.
    let capacity = unsafe { CFStringGetMaximumSizeForEncoding(length, kCFStringEncodingUTF8) };
    if !(1..=65536).contains(&capacity) {
        return None;
    }
    let mut result = vec![0; capacity as usize];
    let mut used = 0;
    // SAFETY: The immutable, retained string still spans the measured range.
    // result has capacity bytes of exclusive storage and used is a separate
    // writable CFIndex. Neither pointer escapes this synchronous conversion.
    let converted = unsafe {
        CFStringGetBytes(
            value,
            CFRange {
                location: 0,
                length,
            },
            kCFStringEncodingUTF8,
            0,
            0,
            result.as_mut_ptr(),
            capacity,
            &mut used,
        )
    };
    if converted != length || used < 0 || used > capacity {
        return None;
    }
    result.truncate(used as usize);
    let value = String::from_utf8(result).ok()?;
    if value.contains('\0') {
        return None;
    }
    let value = value.trim();
    (!value.is_empty()).then(|| value.to_owned())
}

#[cfg(test)]
mod tests {
    use super::super::{resolve_app_version, resolve_app_version_cli};
    use std::{
        fs,
        path::PathBuf,
        process::Command,
        sync::atomic::{AtomicU64, Ordering},
    };
    static SEQUENCE: AtomicU64 = AtomicU64::new(0);
    struct Fixture(PathBuf);
    impl Fixture {
        fn new() -> Self {
            let path = std::env::temp_dir().join(format!(
                "aetower version {} {}.app",
                std::process::id(),
                SEQUENCE.fetch_add(1, Ordering::Relaxed)
            ));
            fs::create_dir_all(path.join("Contents")).unwrap();
            Self(path)
        }
        fn write(&self, value: &str) {
            fs::write(self.0.join("Contents/Info.plist"), format!("<?xml version=\"1.0\" encoding=\"UTF-8\"?><!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\"><plist version=\"1.0\"><dict>{value}</dict></plist>")).unwrap();
        }
        fn path(&self) -> &str {
            self.0.to_str().unwrap()
        }
    }
    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }
    #[test]
    fn string_versions_match_plistbuddy_for_xml_binary_and_symlinks() {
        let fixture = Fixture::new();
        for value in ["1.2.3", "  2.0 β  \n", "版本 &amp; &lt;test&gt;", ""] {
            for binary in [false, true] {
                fixture.write(&format!(
                    "<key>CFBundleShortVersionString</key><string>{value}</string>"
                ));
                if binary {
                    assert!(
                        Command::new("/usr/bin/plutil")
                            .args(["-convert", "binary1"])
                            .arg(fixture.0.join("Contents/Info.plist"))
                            .status()
                            .unwrap()
                            .success()
                    );
                }
                let expected = resolve_app_version_cli(fixture.path());
                assert_eq!(resolve_app_version(fixture.path()), expected);
                if !value.is_empty() {
                    assert_eq!(super::read(fixture.path()), expected);
                }
            }
        }
        let alias = Fixture::new();
        fs::remove_dir_all(&alias.0).unwrap();
        std::os::unix::fs::symlink(&fixture.0, &alias.0).unwrap();
        assert_eq!(
            resolve_app_version(alias.path()),
            resolve_app_version_cli(alias.path())
        );
        fs::remove_file(&alias.0).unwrap();
    }
    #[test]
    fn skips_empty_and_oversized_version_buffers() {
        let fixture = Fixture::new();
        for value in [String::new(), "v".repeat(65_537)] {
            fixture.write(&format!(
                "<key>CFBundleShortVersionString</key><string>{value}</string>"
            ));
            assert_eq!(super::read(fixture.path()), None);
        }
    }

    #[test]
    fn unsupported_missing_and_malformed_versions_keep_cli_results() {
        let fixture = Fixture::new();
        for value in [
            "",
            "<key>CFBundleShortVersionString</key><integer>42</integer>",
            "<key>CFBundleShortVersionString</key><true/>",
            "<key>CFBundleShortVersionString</key><array><string>one</string></array>",
        ] {
            fixture.write(value);
            assert_eq!(super::read(fixture.path()), None);
            assert_eq!(
                resolve_app_version(fixture.path()),
                resolve_app_version_cli(fixture.path())
            );
        }
        for bytes in [b"".as_slice(), b"not a plist", b"bplist00truncated"] {
            fs::write(fixture.0.join("Contents/Info.plist"), bytes).unwrap();
            assert_eq!(super::read(fixture.path()), None);
            assert_eq!(
                resolve_app_version(fixture.path()),
                resolve_app_version_cli(fixture.path())
            );
        }
        fixture.write(&format!("<key>padding</key><string>{}</string><key>CFBundleShortVersionString</key><string>3.0</string>", "x".repeat(1_048_576)));
        assert_eq!(super::read(fixture.path()), None);
        assert_eq!(resolve_app_version(fixture.path()), Some("3.0".to_owned()));
        assert_eq!(
            resolve_app_version(fixture.path()),
            resolve_app_version_cli(fixture.path())
        );
        fs::remove_file(fixture.0.join("Contents/Info.plist")).unwrap();
        assert_eq!(
            resolve_app_version(fixture.path()),
            resolve_app_version_cli(fixture.path())
        );
    }
}
