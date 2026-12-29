#[derive(Debug, Clone, Default)]
pub struct GpuSample {
    pub gpu_percent: f32,
    pub ane_percent: f32,
    pub gpu_memory_bytes: u64,
    pub gpu_temperature_celsius: Option<f32>,
}

/// Sample GPU, Neural Engine, and memory counters directly from IORegistry on macOS.
pub fn sample_gpu() -> Option<GpuSample> {
    platform::sample_gpu()
}

#[cfg(target_os = "macos")]
mod platform {
    use std::{
        ffi::{CStr, CString, c_void},
        ptr,
    };

    use core_foundation_sys::{
        base::{CFGetTypeID, CFRelease, CFTypeRef, kCFAllocatorDefault},
        dictionary::{
            CFDictionaryGetTypeID, CFDictionaryGetValueIfPresent, CFDictionaryRef,
            CFMutableDictionaryRef,
        },
        number::{CFNumberGetTypeID, CFNumberGetValue, kCFNumberSInt64Type},
        string::{
            CFStringCreateWithCString, CFStringGetCString, CFStringGetTypeID, CFStringRef,
            kCFStringEncodingUTF8,
        },
    };

    use super::GpuSample;

    type KernReturn = i32;
    type IoObject = u32;
    type IoIterator = IoObject;
    type IoRegistryEntry = IoObject;
    type MachPort = u32;

    const KERN_SUCCESS: KernReturn = 0;

    #[link(name = "IOKit", kind = "framework")]
    unsafe extern "C" {
        fn IOServiceMatching(name: *const i8) -> CFMutableDictionaryRef;
        fn IOServiceGetMatchingServices(
            master_port: MachPort,
            matching: CFMutableDictionaryRef,
            existing: *mut IoIterator,
        ) -> KernReturn;
        fn IOIteratorNext(iterator: IoIterator) -> IoObject;
        fn IOObjectRelease(object: IoObject) -> KernReturn;
        fn IORegistryEntryCreateCFProperties(
            entry: IoRegistryEntry,
            properties: *mut CFMutableDictionaryRef,
            allocator: *const c_void,
            options: u32,
        ) -> KernReturn;
    }

    struct IoHandle(IoObject);

    impl Drop for IoHandle {
        fn drop(&mut self) {
            // SAFETY: An iterator or its yielded entry transferred exactly one
            // IOKit reference to this non-Clone guard.
            unsafe { IOObjectRelease(self.0) };
        }
    }

    struct Properties(CFDictionaryRef);

    impl Drop for Properties {
        fn drop(&mut self) {
            // SAFETY: This non-null dictionary was returned retained by Create.
            // All utilization and memory values were copied before dropping it.
            unsafe { CFRelease(self.0.cast()) };
        }
    }

    pub fn sample_gpu() -> Option<GpuSample> {
        // SAFETY: The accelerator class name is a static NUL-terminated string.
        let matching = unsafe { IOServiceMatching(c"IOAccelerator".as_ptr()) };
        if matching.is_null() {
            return None;
        }

        let mut iterator: IoIterator = 0;
        // SAFETY: The default IOKit port consumes our non-null matching
        // dictionary even on failure. Only this call writes the iterator slot.
        let result = unsafe { IOServiceGetMatchingServices(0, matching, &mut iterator) };
        if result != KERN_SUCCESS || iterator == 0 {
            return None;
        }

        let iterator = IoHandle(iterator);
        let mut merged = GpuSample::default();
        let mut found = false;

        loop {
            // SAFETY: The iterator is retained for this entire loop. A zero
            // result signals exhaustion and must not be released.
            let entry = unsafe { IOIteratorNext(iterator.0) };
            if entry == 0 {
                break;
            }
            let entry = IoHandle(entry);
            if let Some(sample) = read_entry_sample(&entry) {
                // Utilisation is the busiest accelerator (summing percentages is
                // meaningless), but memory is the total in use across all GPUs —
                // max under-reported VRAM on integrated+discrete Macs.
                merged.gpu_percent = merged.gpu_percent.max(sample.gpu_percent);
                merged.ane_percent = merged.ane_percent.max(sample.ane_percent);
                merged.gpu_memory_bytes = merged
                    .gpu_memory_bytes
                    .saturating_add(sample.gpu_memory_bytes);
                if merged.gpu_temperature_celsius.is_none() {
                    merged.gpu_temperature_celsius = sample.gpu_temperature_celsius;
                }
                found = true;
            }
        }

        found.then_some(merged)
    }

    fn read_entry_sample(entry: &IoHandle) -> Option<GpuSample> {
        let mut properties: CFMutableDictionaryRef = ptr::null_mut();
        // SAFETY: The live accelerator entry is borrowed for this call and
        // the unique out-slot receives a retained dictionary on success.
        let result = unsafe {
            IORegistryEntryCreateCFProperties(entry.0, &mut properties, kCFAllocatorDefault, 0)
        };
        if result != KERN_SUCCESS || properties.is_null() {
            return None;
        }

        Some(read_sample_from_properties(&Properties(properties)))
    }

    fn read_sample_from_properties(owner: &Properties) -> GpuSample {
        let properties = owner.0;
        let performance_stats = dictionary_value(properties, "PerformanceStatistics")
            .filter(|&value| {
                // SAFETY: The properties dictionary retains this non-null CF
                // object. Only a genuine nested dictionary may be queried below.
                unsafe { CFGetTypeID(value) == CFDictionaryGetTypeID() }
            })
            .map_or(properties, |value| value.cast());

        let gpu_percent = number_value(performance_stats, "Device Utilization %")
            .or_else(|| number_value(performance_stats, "Renderer Utilization %"))
            .unwrap_or(0) as f32;
        let gpu_memory_bytes = number_value(performance_stats, "In use system memory")
            .or_else(|| number_value(performance_stats, "Alloc system memory"))
            .unwrap_or(0);
        let ane_percent = number_value(properties, "ane-device-utilization")
            .or_else(|| number_value(properties, "ANE Utilization %"))
            .or_else(|| number_value(performance_stats, "ane-device-utilization"))
            .unwrap_or(0) as f32;

        // GPU temperature from PerformanceStatistics
        let gpu_temperature_celsius = number_value(performance_stats, "GPU Die Temperature")
            .or_else(|| number_value(performance_stats, "gpu-die-temperature"))
            .or_else(|| number_value(performance_stats, "Temperature(C)"))
            .map(|v| {
                let temp = v as f32;
                if temp > 200.0 { temp / 10.0 } else { temp } // some GPUs report in tenths
            })
            .filter(|&t| t > 0.0 && t < 150.0); // sanity check

        GpuSample {
            gpu_percent,
            ane_percent,
            gpu_memory_bytes,
            gpu_temperature_celsius,
        }
    }

    fn dictionary_value(dict: CFDictionaryRef, key: &str) -> Option<CFTypeRef> {
        let cf_key = cf_string(key)?;
        let mut value: *const c_void = ptr::null();
        // SAFETY: The sample owner retains the top-level and nested
        // dictionaries. Get writes a borrowed pointer to an exclusive slot.
        let found = unsafe {
            CFDictionaryGetValueIfPresent(dict, cf_key.0.cast(), &mut value as *mut *const c_void)
        };
        (found != 0 && !value.is_null()).then_some(value)
    }

    fn number_value(dict: CFDictionaryRef, key: &str) -> Option<u64> {
        let value = dictionary_value(dict, key)?;
        // SAFETY: The dictionary retains this non-null CF object. Dispatch
        // by its actual class before conversion. SInt64 gets an exclusive i64
        // and a string gets exactly the supplied UTF-8 byte capacity.
        unsafe {
            let kind = CFGetTypeID(value);
            if kind == CFNumberGetTypeID() {
                let mut number = 0i64;
                let ok =
                    CFNumberGetValue(value.cast(), kCFNumberSInt64Type, (&raw mut number).cast());
                return (ok && number >= 0).then_some(number as u64);
            }
            if kind != CFStringGetTypeID() {
                return None;
            }
            let mut buffer = [0u8; 256];
            if CFStringGetCString(
                value.cast(),
                buffer.as_mut_ptr().cast(),
                buffer.len() as isize,
                kCFStringEncodingUTF8,
            ) == 0
            {
                return None;
            }
            CStr::from_bytes_until_nul(&buffer)
                .ok()?
                .to_str()
                .ok()?
                .parse()
                .ok()
        }
    }

    struct OwnedString(CFStringRef);

    impl Drop for OwnedString {
        fn drop(&mut self) {
            // SAFETY: cf_string transfers one Create reference. The lookup
            // result belongs to the dictionary independently of this key.
            unsafe { CFRelease(self.0.cast()) };
        }
    }

    fn cf_string(value: &str) -> Option<OwnedString> {
        let c_string = CString::new(value).ok()?;
        // SAFETY: Create copies the NUL-terminated UTF-8 bytes before the
        // CString is dropped. A non-null result transfers one retain to the caller.
        let string = unsafe {
            CFStringCreateWithCString(
                kCFAllocatorDefault,
                c_string.as_ptr(),
                kCFStringEncodingUTF8,
            )
        };
        if string.is_null() {
            None
        } else {
            Some(OwnedString(string))
        }
    }

    #[test]
    fn unexpected_statistics_type_uses_top_level_values() -> Result<(), &'static str> {
        use core_foundation_sys::{
            dictionary::{
                CFDictionaryCreate, kCFTypeDictionaryKeyCallBacks, kCFTypeDictionaryValueCallBacks,
            },
            number::kCFBooleanTrue,
        };
        let [Some(stats), Some(utilization), Some(memory)] = [
            "PerformanceStatistics",
            "Device Utilization %",
            "In use system memory",
        ]
        .map(cf_string) else {
            return Err("Could not create property keys");
        };
        let keys = [stats.0.cast(), utilization.0.cast(), memory.0.cast()];
        let text = cf_string("45").ok_or("Could not create a string counter")?;
        // SAFETY: The key and value arrays have three live CF objects each.
        // The CF callbacks retain them on creation, so release only our Create
        // references. The Boolean singleton is borrowed.
        let properties = unsafe {
            let values = [kCFBooleanTrue.cast(), text.0.cast(), kCFBooleanTrue.cast()];
            let dict = CFDictionaryCreate(
                kCFAllocatorDefault,
                keys.as_ptr(),
                values.as_ptr(),
                keys.len() as isize,
                &kCFTypeDictionaryKeyCallBacks,
                &kCFTypeDictionaryValueCallBacks,
            );
            assert!(!dict.is_null());
            Properties(dict)
        };
        let sample = read_sample_from_properties(&properties);
        assert_eq!(sample.gpu_percent, 45.0);
        assert_eq!(sample.gpu_memory_bytes, 0);
        Ok(())
    }
}

#[cfg(not(target_os = "macos"))]
mod platform {
    use super::GpuSample;

    pub fn sample_gpu() -> Option<GpuSample> {
        None
    }
}
