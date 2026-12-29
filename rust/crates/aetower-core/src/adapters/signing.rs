//! Resolve signatures outside the adapter lock, once per executable per pass.

use super::{CODESIGN_PATH, MAX_BACKGROUND_SIGNING_PER_TICK};
use aetower_model::EntitySnapshot;
use parking_lot::Mutex;
use std::{
    collections::{HashMap, HashSet},
    io::{self, ErrorKind, Read},
    os::{fd::OwnedFd, unix::net::UnixStream},
    process::{Child, Command, Stdio},
    sync::Arc,
    time::{Duration, Instant},
};

const CODESIGN_TIMEOUT: Duration = Duration::from_millis(150);
const MAX_DETAILS_BYTES: usize = 256 * 1024;
type Verdict = (String, bool);

#[derive(Default)]
pub(super) struct Cache(Mutex<HashMap<String, Verdict>>);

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

    pub(super) fn enrich(&mut self, entity: &mut EntitySnapshot) {
        self.enrich_with(entity, resolve);
    }

    fn enrich_with(
        &mut self,
        entity: &mut EntitySnapshot,
        lookup: impl FnOnce(&str) -> io::Result<Verdict>,
    ) {
        let Some(path) = entity.executable_path.as_deref() else {
            return;
        };
        let cached = self.cache.0.lock().get(path).cloned();
        let verdict = if let Some(hit) = cached {
            hit
        } else if self.failed.contains(path) {
            ("unknown".to_owned(), false)
        } else {
            if entity.network_connections.is_empty() {
                if self.remaining == 0 {
                    return;
                }
                self.remaining -= 1;
            }
            match lookup(path) {
                Ok(verdict) => {
                    self.cache.0.lock().insert(path.to_owned(), verdict.clone());
                    verdict
                }
                Err(_) => {
                    // Retry transient failures next tick, even for an active connection.
                    self.failed.insert(path.to_owned());
                    ("unknown".to_owned(), false)
                }
            }
        };
        (entity.signing_classification, entity.is_adhoc) = verdict;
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
mod tests {
    use super::*;

    fn entity(path: &str) -> EntitySnapshot {
        EntitySnapshot {
            executable_path: Some(path.to_owned()),
            signing_classification: "unresolved".into(),
            ..Default::default()
        }
    }

    #[test]
    fn only_distinct_background_misses_spend_the_budget() {
        let cache = Arc::<Cache>::default();
        let mut pass = SigningPass::new(Arc::clone(&cache));
        for id in 0..4 {
            let path = id.to_string();
            let mut item = entity(&path);
            pass.enrich_with(&mut item, |_| {
                assert!(cache.0.try_lock().is_some(), "lock held across codesign");
                Ok(("adhoc".into(), true))
            });
            let mut duplicate = entity(&path);
            pass.enrich_with(&mut duplicate, |_| panic!("duplicate lookup"));
            assert_eq!(duplicate.signing_classification, "adhoc");
            assert!(duplicate.is_adhoc);
        }

        let mut deferred = entity("deferred");
        pass.enrich_with(&mut deferred, |_| panic!("background budget exceeded"));
        assert_eq!(deferred.signing_classification, "unresolved");
        deferred.network_connections.push(Default::default());
        pass.enrich_with(&mut deferred, |_| Ok(("unsigned".into(), false)));
        assert_eq!(deferred.signing_classification, "unsigned");
        assert!(super::super::entity_is_reputation_candidate(&deferred));

        let mut next = SigningPass::new(cache);
        next.enrich_with(&mut entity("deferred"), |_| panic!("lost cached verdict"));
        assert_eq!(next.remaining, 4);
    }

    #[test]
    fn failed_lookups_are_unknown_and_retry_only_on_a_later_tick() {
        let cache = Arc::<Cache>::default();
        let mut pass = SigningPass::new(Arc::clone(&cache));
        let mut item = entity("app");
        item.network_connections.push(Default::default());
        item.is_adhoc = true;
        pass.enrich_with(&mut item, |_| Err(ErrorKind::NotFound.into()));
        assert_eq!(item.signing_classification, "unknown");
        assert!(!super::super::entity_is_reputation_candidate(&item));
        pass.enrich_with(&mut item, |_| panic!("retried failed path in same tick"));
        assert_eq!(pass.remaining, 4);
        SigningPass::new(cache).enrich_with(&mut item, |_| Ok(("developer_id".into(), false)));
        assert_eq!(item.signing_classification, "developer_id");
    }

    fn probe(script: &str) -> io::Result<Probe> {
        let mut command = Command::new("/bin/sh");
        command.args(["-c", script]);
        Probe::start(command)
    }

    #[test]
    fn verdict_uses_complete_stderr_and_exit_status() -> io::Result<()> {
        for (script, class, adhoc) in [
            (
                "head -c 200000 /dev/zero >&2; printf '\\nAuthority=Developer ID Application: Example\\n' >&2",
                "developer_id",
                false,
            ),
            ("echo Authority=ignored; exit 0", "adhoc", true),
            ("exit 1", "unsigned", false),
        ] {
            let verdict = probe(script)?.verdict(Instant::now() + Duration::from_secs(3))?;
            assert_eq!(verdict, (class.to_owned(), adhoc));
        }
        Ok(())
    }

    #[test]
    fn timed_out_and_oversized_probes_are_reaped() -> io::Result<()> {
        for (script, timeout, kind) in [
            ("exec sleep 10", 80, ErrorKind::TimedOut),
            ("exec 2>&-; exec sleep 10", 80, ErrorKind::TimedOut),
            ("exec yes line >&2", 3000, ErrorKind::InvalidData),
        ] {
            let child = probe(script)?;
            #[cfg(target_os = "linux")]
            let pid = child.child.id();
            let started = Instant::now();
            let result = child.verdict(started + Duration::from_millis(timeout));
            assert_eq!(result.unwrap_err().kind(), kind);
            assert!(started.elapsed() < Duration::from_secs(5));
            #[cfg(target_os = "linux")]
            assert!(!std::path::Path::new(&format!("/proc/{pid}")).exists());
        }
        Ok(())
    }

    #[test]
    fn inherited_writer_cannot_hold_an_exited_probe_open() -> io::Result<()> {
        let (stderr, _writer) = UnixStream::pair()?;
        stderr.set_nonblocking(true)?;
        let mut child = Command::new("/bin/sh").args(["-c", "exit 0"]).spawn()?;
        child.wait()?;
        let result = Probe { child, stderr }.verdict(Instant::now() + Duration::from_millis(50));
        assert_eq!(result.unwrap_err().kind(), ErrorKind::TimedOut);
        Ok(())
    }
}
