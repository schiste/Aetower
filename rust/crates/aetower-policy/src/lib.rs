use serde::{Deserialize, Serialize};

pub const WAKEUPS_WARNING: f32 = 12_000.0;
pub const WAKEUPS_CRITICAL: f32 = 25_000.0;

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, PartialOrd, Ord)]
#[serde(rename_all = "kebab-case")]
pub enum SeverityBand {
    Info,
    Warning,
    Critical,
}

impl SeverityBand {
    pub fn score(self) -> u8 {
        match self {
            Self::Info => 1,
            Self::Warning => 2,
            Self::Critical => 3,
        }
    }
}
