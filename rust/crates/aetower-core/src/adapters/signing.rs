//! Resolve signatures outside the adapter lock, once per executable per pass.

use super::{CODESIGN_PATH, MAX_BACKGROUND_SIGNING_PER_TICK};
use aetower_model::EntitySnapshot;
use parking_lot::Mutex;
use std::{
    collections::{HashMap, HashSet, VecDeque},
    io::{self, ErrorKind, Read},
    os::{
        fd::OwnedFd,
        unix::{fs::MetadataExt, net::UnixStream},
    },
    process::{Child, Command, Stdio},
    sync::{Arc, OnceLock},
    time::{Duration, Instant},
};

const CODESIGN_TIMEOUT: Duration = Duration::from_millis(150);
const MAX_DETAILS_BYTES: usize = 256 * 1024;
const CAPACITY: usize = 512;
const SIGNING_TTL: Duration = Duration::from_secs(300);
type Verdict = (String, bool);
type Slot = Arc<OnceLock<Option<Verdict>>>;

/// The same observation must back signing and any subsequent reputation lookup.
#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq)]
pub(super) struct ExecutableIdentity {
    device: u64,
    inode: u64,
    size: u64,
    modified: (i64, i64),
    changed: (i64, i64),
}

impl ExecutableIdentity {
    pub(super) fn read(path: &str) -> Option<Self> {
        let file = std::fs::metadata(path).ok()?;
        file.is_file().then(|| Self {
            device: file.dev(),
            inode: file.ino(),
            size: file.size(),
            modified: (file.mtime(), file.mtime_nsec()),
            changed: (file.ctime(), file.ctime_nsec()),
        })
    }
}

#[derive(Default)]
struct Slots {
    entries: HashMap<ExecutableIdentity, Slot>,
    // Completion order bounds both absolute age and capacity without scanning
    // the map or evicting a probe still shared by concurrent passes.
    completed: VecDeque<(Instant, ExecutableIdentity)>,
}

impl Slots {
    fn slot(&mut self, id: ExecutableIdentity, now: Instant, may_probe: bool) -> Option<Slot> {
        while self
            .completed
            .front()
            .is_some_and(|(at, _)| now.saturating_duration_since(*at) >= SIGNING_TTL)
        {
            self.evict_oldest();
        }
        if let Some(slot) = self.entries.get(&id) {
            return Some(Arc::clone(slot));
        }
        if !may_probe {
            return None;
        }
        let slot = Slot::default();
        if self.entries.len() >= CAPACITY && !self.evict_oldest() {
            // Every slot is in flight. Still serve connected processes.
            return Some(slot);
        }
        self.entries.insert(id, Arc::clone(&slot));
        Some(slot)
    }

    fn evict_oldest(&mut self) -> bool {
        let Some((_, id)) = self.completed.pop_front() else {
            return false;
        };
        self.entries.remove(&id);
        true
    }

    fn finish(&mut self, id: ExecutableIdentity, slot: &Slot, success: bool, now: Instant) {
        if !self
            .entries
            .get(&id)
            .is_some_and(|entry| Arc::ptr_eq(entry, slot))
        {
            return;
        }
        if success {
            self.completed.push_back((now, id));
        } else {
            self.entries.remove(&id);
        }
    }
}

#[derive(Default)]
pub(super) struct Cache(Mutex<Slots>);

pub(super) struct SigningPass {
    cache: Arc<Cache>,
    failed: HashSet<String>,
    remaining: usize,
}

impl SigningPass {
    pub(super) fn new(cache: Arc<Cache>) -> Self {
        Self {
            cache,
            failed: HashSet::new(),
            remaining: MAX_BACKGROUND_SIGNING_PER_TICK,
        }
    }

    pub(super) fn enrich(&mut self, entity: &mut EntitySnapshot) -> Option<ExecutableIdentity> {
        self.enrich_with(entity, resolve)
    }

    fn enrich_with(
        &mut self,
        entity: &mut EntitySnapshot,
        lookup: impl FnOnce(&str) -> io::Result<Verdict>,
    ) -> Option<ExecutableIdentity> {
        let path = entity.executable_path.as_deref()?;
        if !self.failed.contains(path)
            && let Some(id) = ExecutableIdentity::read(path)
        {
            let background = entity.network_connections.is_empty();
            let may_probe = !background || self.remaining > 0;
            let slot = self.cache.0.lock().slot(id, Instant::now(), may_probe)?;
            let result = if let Some(hit) = slot.get() {
                hit.as_ref()
            } else {
                if !may_probe {
                    return None;
                }
                let mut initialized = false;
                let verdict = slot.get_or_init(|| {
                    initialized = true;
                    if background {
                        self.remaining -= 1;
                    }
                    let verdict = lookup(path).ok()?;
                    (ExecutableIdentity::read(path) == Some(id)).then_some(verdict)
                });
                if initialized {
                    self.cache
                        .0
                        .lock()
                        .finish(id, &slot, verdict.is_some(), Instant::now());
                }
                // A waiter may refer to another hard link or a newly replaced path.
                verdict
                    .as_ref()
                    .filter(|_| initialized || ExecutableIdentity::read(path) == Some(id))
            };
            if let Some(verdict) = result {
                (entity.signing_classification, entity.is_adhoc) = verdict.clone();
                return Some(id);
            }
        }
        // Only this pass suppresses retry of a failed or changed executable.
        self.failed.insert(path.to_owned());
        entity.signing_classification = "unknown".to_owned();
        entity.is_adhoc = false;
        None
    }
}

fn resolve(path: &str) -> io::Result<Verdict> {
    let deadline = Instant::now() + CODESIGN_TIMEOUT;
    let mut command = Command::new(CODESIGN_PATH);
    command.args(["-dvvv", path]);
    Probe::start(command)?.verdict(deadline)
}

struct Probe {
    child: Child,
    stderr: UnixStream,
}

impl Probe {
    fn start(mut command: Command) -> io::Result<Self> {
        // Only stderr carries signing details. Keep its parent end nonblocking
        // so neither a full buffer nor an inherited descriptor can stall a tick.
        let (stderr, writer) = UnixStream::pair()?;
        stderr.set_nonblocking(true)?;
        let child = command
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::from(OwnedFd::from(writer)))
            .spawn()?;
        Ok(Self { child, stderr })
    }

    fn verdict(mut self, deadline: Instant) -> io::Result<Verdict> {
        let mut bytes = Vec::new();
        let mut chunk = [0; 8192];
        let mut eof = false;
        while Instant::now() < deadline {
            if !eof {
                match self.stderr.read(&mut chunk) {
                    Ok(0) => eof = true,
                    Ok(n) if bytes.len() + n <= MAX_DETAILS_BYTES => {
                        bytes.extend_from_slice(&chunk[..n]);
                        continue;
                    }
                    Ok(_) => return Err(ErrorKind::InvalidData.into()),
                    Err(error) if error.kind() == ErrorKind::Interrupted => continue,
                    Err(error) if error.kind() == ErrorKind::WouldBlock => {}
                    Err(error) => return Err(error),
                }
            }
            if eof && let Some(status) = self.child.try_wait()? {
                if status.code().is_none() {
                    return Err(io::Error::other("codesign terminated by signal"));
                }
                let authorities = String::from_utf8_lossy(&bytes)
                    .lines()
                    .filter_map(|line| line.trim().strip_prefix("Authority="))
                    .map(str::to_owned)
                    .collect::<Vec<_>>();
                return Ok(aetower_model::classify_signature(
                    status.success(),
                    &authorities,
                ));
            }
            std::thread::sleep(
                Duration::from_millis(2).min(deadline.saturating_duration_since(Instant::now())),
            );
        }
        Err(ErrorKind::TimedOut.into())
    }
}

impl Drop for Probe {
    fn drop(&mut self) {
        // kill is a no-op if try_wait already reaped the child.
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

#[cfg(test)]
mod tests;
