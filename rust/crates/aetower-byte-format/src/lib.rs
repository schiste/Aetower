//! Aetower's internal display contracts. Numeric byte fields are never scaled.
//! Finder storage uses decimal units. Some older summaries use KB labels for
//! binary multiples; changing those strings requires a compatibility review.

#[derive(Clone, Copy, Debug)]
pub enum ByteStyle {
    Storage,
    Engine,
    Adapter,
    Mcp,
    Bridge,
    CommandLine,
}

impl ByteStyle {
    pub fn render(self, bytes: u64) -> String {
        const IEC: [&str; 4] = ["B", "KiB", "MiB", "GiB"];
        const SHORT: [&str; 6] = ["B", "KB", "MB", "GB", "TB", "PB"];
        let (base, labels, top): (u64, &[&str], usize) = match self {
            Self::Storage => (1000, &SHORT, 3),
            Self::Engine | Self::Adapter => (1024, &IEC, 3),
            Self::Mcp | Self::Bridge => (1024, &SHORT, 4),
            Self::CommandLine => (1024, &SHORT, 5),
        };
        let mut unit = 0;
        let mut divisor = 1;
        while unit < top && bytes >= divisor * base {
            divisor *= base;
            unit += 1;
        }
        // The engine reports small diagnostic values as exact byte counts.
        if unit == 0 || (matches!(self, Self::Engine) && unit == 1) {
            return format!("{bytes} B");
        }
        let scaled = bytes as f64 / divisor as f64;
        let precision = match self {
            Self::Engine if unit == 3 => 2,
            Self::Mcp => 2,
            Self::Bridge if scaled >= 10.0 => 0,
            _ => 1,
        };
        format!("{scaled:.precision$} {}", labels[unit])
    }
}

#[cfg(test)]
mod tests {
    use super::ByteStyle::*;

    #[test]
    fn thresholds_and_precision_are_part_of_the_contract() {
        for (style, bytes, expected) in [
            (Storage, 999, "999 B"),
            (Storage, 1000, "1.0 KB"),
            (Storage, 7_516_192_768, "7.5 GB"),
            (Adapter, 1000, "1000 B"),
            (Adapter, 1024, "1.0 KiB"),
            (Engine, 1024, "1024 B"),
            (Engine, 1 << 20, "1.0 MiB"),
            (Engine, 7 << 30, "7.00 GiB"),
            (Bridge, 10239, "10.0 KB"),
            (Bridge, 10240, "10 KB"),
            (Mcp, 1536, "1.50 KB"),
            (CommandLine, 1536, "1.5 KB"),
        ] {
            assert_eq!(style.render(bytes), expected, "{style:?}, {bytes}");
        }
    }

    #[test]
    fn zero_and_large_values_keep_per_surface_unit_limits() {
        for (style, expected) in [
            (Storage, "18446744073.7 GB"),
            (Adapter, "17179869184.0 GiB"),
            (Engine, "17179869184.00 GiB"),
            (Bridge, "16777216 TB"),
            (Mcp, "16777216.00 TB"),
            (CommandLine, "16384.0 PB"),
        ] {
            assert_eq!(style.render(0), "0 B");
            assert_eq!(style.render(u64::MAX), expected, "{style:?}");
        }
    }
}
