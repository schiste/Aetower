use super::*;

pub(super) const STORAGE_LEDGER_FSEVENTS_SOURCE: &str = "aetower-fsevents";
pub(super) const STORAGE_NATIVE_FSEVENTS_SOURCE: &str = "aetower-native-fsevents";

const FSEVENT_FLAG_MUST_SCAN_SUBDIRS: u64 = 0x0000_0001;
const FSEVENT_FLAG_USER_DROPPED: u64 = 0x0000_0002;
const FSEVENT_FLAG_KERNEL_DROPPED: u64 = 0x0000_0004;
const FSEVENT_FLAG_EVENT_IDS_WRAPPED: u64 = 0x0000_0008;

#[derive(Clone, Debug, Default)]
pub(super) struct NativeStorageEventBatch {
    pub(super) records: Vec<StorageFilesystemEventRecord>,
    pub(super) cursor: Option<u64>,
    pub(super) unknown_gap_roots: BTreeSet<String>,
    pub(super) status: String,
    pub(super) detail: String,
}

pub(super) fn storage_event_flags_indicate_unknown_gap(flags: u64) -> bool {
    flags
        & (FSEVENT_FLAG_MUST_SCAN_SUBDIRS
            | FSEVENT_FLAG_USER_DROPPED
            | FSEVENT_FLAG_KERNEL_DROPPED
            | FSEVENT_FLAG_EVENT_IDS_WRAPPED)
        != 0
}

pub(super) fn poll_native_storage_filesystem_events(
    roots: &[PathBuf],
    since_event_id: Option<u64>,
    now_millis: u64,
) -> NativeStorageEventBatch {
    native::poll(roots, since_event_id, now_millis)
}

#[cfg(target_os = "macos")]
mod native {
    use std::{
        ffi::{CStr, CString},
        os::raw::{c_char, c_double, c_long, c_void},
    };

    use super::*;

    type CFAllocatorRef = *const c_void;
    type CFArrayRef = *const c_void;
    type CFIndex = c_long;
    type CFRunLoopMode = *const c_void;
    type CFRunLoopRef = *mut c_void;
    type CFStringEncoding = u32;
    type CFStringRef = *const c_void;
    type CFTimeInterval = c_double;
    type FSEventStreamEventFlags = u32;
    type FSEventStreamEventId = u64;
    type FSEventStreamRef = *mut c_void;

    const NATIVE_FSEVENTS_POLL_MILLIS: u64 = 25;
    const NATIVE_FSEVENTS_MAX_EVENTS: usize = 1024;
    const K_CF_STRING_ENCODING_UTF8: CFStringEncoding = 0x0800_0100;
    const K_FSEVENT_STREAM_CREATE_FLAG_FILE_EVENTS: u32 = 0x0000_0010;
    const K_CF_RUN_LOOP_RUN_TIMED_OUT: i32 = 3;

    #[repr(C)]
    struct FSEventStreamContext {
        version: CFIndex,
        info: *mut c_void,
        retain: Option<unsafe extern "C" fn(*const c_void) -> *const c_void>,
        release: Option<unsafe extern "C" fn(*const c_void)>,
        copy_description: Option<unsafe extern "C" fn(*const c_void) -> CFStringRef>,
    }

    type FSEventStreamCallback = unsafe extern "C" fn(
        FSEventStreamRef,
        *mut c_void,
        usize,
        *mut c_void,
        *const FSEventStreamEventFlags,
        *const FSEventStreamEventId,
    );

    #[link(name = "CoreFoundation", kind = "framework")]
    unsafe extern "C" {
        static kCFRunLoopDefaultMode: CFRunLoopMode;

        fn CFArrayCreate(
            allocator: CFAllocatorRef,
            values: *const *const c_void,
            num_values: CFIndex,
            callbacks: *const c_void,
        ) -> CFArrayRef;
        fn CFRelease(cf: *const c_void);
        fn CFRunLoopGetCurrent() -> CFRunLoopRef;
        fn CFRunLoopRunInMode(
            mode: CFRunLoopMode,
            seconds: CFTimeInterval,
            return_after_source_handled: u8,
        ) -> i32;
        fn CFStringCreateWithCString(
            allocator: CFAllocatorRef,
            c_str: *const c_char,
            encoding: CFStringEncoding,
        ) -> CFStringRef;
    }

    #[link(name = "CoreServices", kind = "framework")]
    unsafe extern "C" {
        fn FSEventStreamCreate(
            allocator: CFAllocatorRef,
            callback: FSEventStreamCallback,
            context: *mut FSEventStreamContext,
            paths_to_watch: CFArrayRef,
            since_when: FSEventStreamEventId,
            latency: CFTimeInterval,
            flags: u32,
        ) -> FSEventStreamRef;
        fn FSEventStreamInvalidate(stream_ref: FSEventStreamRef);
        fn FSEventStreamRelease(stream_ref: FSEventStreamRef);
        fn FSEventStreamScheduleWithRunLoop(
            stream_ref: FSEventStreamRef,
            run_loop: CFRunLoopRef,
            run_loop_mode: CFRunLoopMode,
        );
        fn FSEventStreamStart(stream_ref: FSEventStreamRef) -> u8;
        fn FSEventStreamStop(stream_ref: FSEventStreamRef);
        fn FSEventsGetCurrentEventId() -> FSEventStreamEventId;
    }

    struct CallbackState {
        roots: Vec<String>,
        now_millis: u64,
        records: Vec<StorageFilesystemEventRecord>,
        unknown_gap_roots: BTreeSet<String>,
        latest_event_id: Option<u64>,
        truncated: bool,
        consumed: usize,
        invalid_input: bool,
    }

    // Declare after the context it borrows, so unwind also unschedules the
    // stream before releasing the callback state and its path strings.
    struct ScheduledStream {
        handle: FSEventStreamRef,
        started: bool,
    }

    impl Drop for ScheduledStream {
        fn drop(&mut self) {
            // SAFETY: This is the unique owner of the non-null Create result
            // on its scheduling thread. Invalidation removes the run-loop source.
            unsafe {
                if self.started {
                    FSEventStreamStop(self.handle);
                }
                FSEventStreamInvalidate(self.handle);
                FSEventStreamRelease(self.handle);
            }
        }
    }

    pub(super) fn poll(
        roots: &[PathBuf],
        since_event_id: Option<u64>,
        now_millis: u64,
    ) -> NativeStorageEventBatch {
        if roots.is_empty() {
            return NativeStorageEventBatch {
                status: "native_fsevents_no_roots".to_owned(),
                detail: "no roots requested".to_owned(),
                ..NativeStorageEventBatch::default()
            };
        }
        let roots = roots
            .iter()
            .map(|root| root.display().to_string())
            .filter(|root| !root.trim().is_empty())
            .collect::<Vec<_>>();
        if roots.is_empty() {
            return NativeStorageEventBatch {
                status: "native_fsevents_no_roots".to_owned(),
                detail: "no non-empty roots requested".to_owned(),
                ..NativeStorageEventBatch::default()
            };
        }
        // SAFETY: CoreServices returns a scalar and takes no pointers.
        let current_event_id = unsafe { FSEventsGetCurrentEventId() };
        let Some(since_event_id) = since_event_id else {
            return NativeStorageEventBatch {
                cursor: Some(current_event_id),
                status: "native_fsevents_cursor_seeded".to_owned(),
                detail: "seeded native FSEvents cursor; future calls ingest from this point"
                    .to_owned(),
                ..NativeStorageEventBatch::default()
            };
        };

        let Some(paths_array) = create_cf_paths_array(&roots) else {
            return NativeStorageEventBatch {
                cursor: Some(since_event_id),
                status: "native_fsevents_paths_failed".to_owned(),
                detail: "could not create FSEvents path array".to_owned(),
                ..NativeStorageEventBatch::default()
            };
        };
        let mut state = CallbackState {
            roots: roots.clone(),
            now_millis,
            records: Vec::new(),
            unknown_gap_roots: BTreeSet::new(),
            latest_event_id: None,
            truncated: false,
            consumed: 0,
            invalid_input: false,
        };
        let mut context = FSEventStreamContext {
            version: 0,
            info: (&raw mut state).cast::<c_void>(),
            retain: None,
            release: None,
            copy_description: None,
        };
        // SAFETY: The version-zero C context points to an unmoved local.
        // Its lifetime and the path array extend through stream invalidation.
        // FileEvents without UseCFTypes supplies a C string pointer array.
        let stream = unsafe {
            FSEventStreamCreate(
                std::ptr::null(),
                fsevents_callback,
                &mut context,
                paths_array.array,
                since_event_id as FSEventStreamEventId,
                NATIVE_FSEVENTS_POLL_MILLIS as CFTimeInterval / 1000.0,
                K_FSEVENT_STREAM_CREATE_FLAG_FILE_EVENTS,
            )
        };
        if stream.is_null() {
            return NativeStorageEventBatch {
                cursor: Some(since_event_id),
                status: "native_fsevents_stream_failed".to_owned(),
                detail: "CoreServices refused to create FSEvents stream".to_owned(),
                ..NativeStorageEventBatch::default()
            };
        }

        // SAFETY: The new stream is scheduled only on this thread's current
        // run loop, in the same default mode used by the pump below.
        unsafe {
            FSEventStreamScheduleWithRunLoop(stream, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
        }
        // SAFETY: The stream was scheduled above and has not been started.
        let started = unsafe { FSEventStreamStart(stream) } != 0;
        let owner = ScheduledStream {
            handle: stream,
            started,
        };
        if started {
            let deadline = Instant::now() + Duration::from_millis(NATIVE_FSEVENTS_POLL_MILLIS);
            while Instant::now() < deadline
                && state.consumed < NATIVE_FSEVENTS_MAX_EVENTS
                && !state.invalid_input
            {
                let remaining = deadline.saturating_duration_since(Instant::now());
                // SAFETY: Pump on the scheduling thread with no live Rust
                // reference into the callback state during callback delivery.
                let result = unsafe {
                    CFRunLoopRunInMode(kCFRunLoopDefaultMode, remaining.as_secs_f64(), 1)
                };
                if result == K_CF_RUN_LOOP_RUN_TIMED_OUT {
                    break;
                }
            }
        }
        drop(owner);
        if state.invalid_input {
            state.unknown_gap_roots.extend(roots.iter().cloned());
        }

        let cursor = if !started || state.invalid_input || state.truncated {
            state.latest_event_id.or(Some(since_event_id))
        } else {
            state.latest_event_id.or(Some(current_event_id))
        };
        let status = if !started {
            "native_fsevents_start_failed"
        } else if state.truncated {
            "native_fsevents_backlog"
        } else if state.invalid_input {
            "native_fsevents_unknown_gap"
        } else if state.records.is_empty() {
            "native_fsevents_idle"
        } else if state.unknown_gap_roots.is_empty() {
            "native_fsevents_ingested"
        } else {
            "native_fsevents_unknown_gap"
        };
        NativeStorageEventBatch {
            detail: if state.truncated {
                format!(
                    "native FSEvents poll read {} event(s) for {} root(s); backlog remains",
                    state.records.len(),
                    roots.len()
                )
            } else {
                format!(
                    "native FSEvents poll read {} event(s) for {} root(s)",
                    state.records.len(),
                    roots.len()
                )
            },
            status: status.to_owned(),
            records: state.records,
            unknown_gap_roots: state.unknown_gap_roots,
            cursor,
        }
    }

    unsafe extern "C" fn fsevents_callback(
        _stream: FSEventStreamRef,
        client_info: *mut c_void,
        event_count: usize,
        event_paths: *mut c_void,
        event_flags: *const FSEventStreamEventFlags,
        event_ids: *const FSEventStreamEventId,
    ) {
        let client = client_info.cast::<CallbackState>();
        if client.is_null() || !client.is_aligned() || event_count == 0 {
            return;
        }
        // SAFETY: FSEvents returns our exact context on the scheduling thread
        // during the pump. The callback never yields or re-enters the run loop.
        let state = unsafe { &mut *client };
        let paths = event_paths.cast::<*const c_char>();
        if paths.is_null()
            || !paths.is_aligned()
            || event_flags.is_null()
            || !event_flags.is_aligned()
            || event_ids.is_null()
            || !event_ids.is_aligned()
        {
            state.invalid_input = true;
            return;
        }
        let count = event_count.min(NATIVE_FSEVENTS_MAX_EVENTS.saturating_sub(state.consumed));
        state.truncated |= count < event_count;
        state.consumed += count;
        for index in 0..count {
            // SAFETY: CoreServices supplies event_count entries in each of
            // the three parallel arrays. The prefix is capped at 1,024.
            let (path_ptr, flags, event_id) = unsafe {
                (
                    *paths.add(index),
                    u64::from(*event_flags.add(index)),
                    *event_ids.add(index),
                )
            };
            if path_ptr.is_null() {
                state.invalid_input = true;
                continue;
            }
            // SAFETY: Without UseCFTypes each non-null entry points to a
            // NUL-terminated string valid until this callback returns.
            let path = unsafe { CStr::from_ptr(path_ptr) }
                .to_string_lossy()
                .into_owned();
            if path.trim().is_empty() {
                state.invalid_input = true;
                continue;
            }
            state.latest_event_id = Some(state.latest_event_id.unwrap_or(0).max(event_id));
            if storage_event_flags_indicate_unknown_gap(flags) {
                mark_unknown_gap_roots_for_path(&path, &state.roots, &mut state.unknown_gap_roots);
            }
            state.records.push(StorageFilesystemEventRecord {
                timestamp_millis: Some(state.now_millis),
                path: Some(path),
                event_id: Some(event_id),
                flags: Some(flags),
                source: Some(STORAGE_NATIVE_FSEVENTS_SOURCE.to_owned()),
                event_count: None,
            });
        }
    }

    fn mark_unknown_gap_roots_for_path(
        path: &str,
        roots: &[String],
        unknown_gap_roots: &mut BTreeSet<String>,
    ) {
        if roots.is_empty() {
            unknown_gap_roots.insert(path.to_owned());
            return;
        }
        let path = Path::new(path);
        for root in roots {
            let root_path = Path::new(root);
            if path_is_under_root(&path.display().to_string(), root_path)
                || path_is_under_root(root, path)
            {
                unknown_gap_roots.insert(root.clone());
            }
        }
    }

    struct CFPathArray {
        array: CFArrayRef,
        strings: Vec<CFStringRef>,
    }

    impl Drop for CFPathArray {
        fn drop(&mut self) {
            // SAFETY: We own each non-null Create result exactly once.
            // Null callbacks mean the array does not release the strings.
            unsafe {
                if !self.array.is_null() {
                    CFRelease(self.array);
                }
                for string in &self.strings {
                    CFRelease(*string);
                }
            }
        }
    }

    fn create_cf_paths_array(roots: &[String]) -> Option<CFPathArray> {
        // With null array callbacks, we own each string through array teardown.
        let mut paths = CFPathArray {
            array: std::ptr::null(),
            strings: Vec::with_capacity(roots.len()),
        };
        for root in roots {
            let c_root = CString::new(root.as_str()).ok()?;
            // SAFETY: A live CString provides terminated UTF-8 bytes that
            // CoreFoundation copies before returning.
            let string = unsafe {
                CFStringCreateWithCString(
                    std::ptr::null(),
                    c_root.as_ptr(),
                    K_CF_STRING_ENCODING_UTF8,
                )
            };
            if string.is_null() {
                return None;
            }
            paths.strings.push(string);
        }
        // SAFETY: The array copies exactly the initialized pointer entries.
        // CFPathArray keeps the pointed-to strings alive until array teardown.
        paths.array = unsafe {
            CFArrayCreate(
                std::ptr::null(),
                paths.strings.as_ptr(),
                paths.strings.len() as CFIndex,
                std::ptr::null(),
            )
        };
        if paths.array.is_null() {
            return None;
        }
        Some(paths)
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        #[test]
        fn discarded_paths_consume_capacity_before_a_second_callback() {
            let mut state = CallbackState {
                roots: vec!["/tmp".into()],
                now_millis: 7,
                records: vec![],
                unknown_gap_roots: BTreeSet::new(),
                latest_event_id: None,
                truncated: false,
                consumed: 0,
                invalid_input: false,
            };
            let mut paths = [c"".as_ptr(); NATIVE_FSEVENTS_MAX_EVENTS];
            paths[0] = c"/tmp/a".as_ptr();
            let flags = [0; NATIVE_FSEVENTS_MAX_EVENTS];
            let ids = [8; NATIVE_FSEVENTS_MAX_EVENTS];
            for count in [NATIVE_FSEVENTS_MAX_EVENTS, 1] {
                // SAFETY: All three arrays have at least count live entries,
                // all C strings are static, and this call exclusively borrows state.
                unsafe {
                    fsevents_callback(
                        std::ptr::null_mut(),
                        (&raw mut state).cast(),
                        count,
                        paths.as_mut_ptr().cast(),
                        flags.as_ptr(),
                        ids.as_ptr(),
                    );
                }
            }
            assert_eq!(state.records.len(), 1);
            assert_eq!(state.consumed, NATIVE_FSEVENTS_MAX_EVENTS);
            assert_eq!(state.latest_event_id, Some(8));
            assert!(state.truncated && state.invalid_input);
        }
    }
}

#[cfg(not(target_os = "macos"))]
mod native {
    use super::*;

    pub(super) fn poll(
        _roots: &[PathBuf],
        _since_event_id: Option<u64>,
        _now_millis: u64,
    ) -> NativeStorageEventBatch {
        NativeStorageEventBatch {
            status: "native_fsevents_unsupported".to_owned(),
            detail: "native FSEvents ingestion is available on macOS only".to_owned(),
            ..NativeStorageEventBatch::default()
        }
    }
}
