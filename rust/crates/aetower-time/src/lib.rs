use std::time::{Duration, SystemTime, UNIX_EPOCH};

pub const FAST_TICK: Duration = Duration::from_millis(2000);
pub const ADAPTER_TICK: Duration = Duration::from_millis(1000);

pub fn now_millis() -> u64 {
    epoch_millis(SystemTime::now())
}

fn epoch_millis(time: SystemTime) -> u64 {
    duration_millis(time.duration_since(UNIX_EPOCH).unwrap_or_default())
}

fn duration_millis(duration: Duration) -> u64 {
    u64::try_from(duration.as_millis()).unwrap_or(u64::MAX)
}

#[test]
fn epoch_conversion_saturates() {
    assert_eq!(epoch_millis(UNIX_EPOCH - Duration::from_secs(1)), 0);
    assert_eq!(epoch_millis(UNIX_EPOCH + Duration::from_millis(123)), 123);
    assert_eq!(duration_millis(Duration::MAX), u64::MAX);
}
