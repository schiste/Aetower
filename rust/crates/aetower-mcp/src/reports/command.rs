//! Bounded report subprocesses. Drive all three streams on the calling thread:
//! neither a blocked writer nor an inherited descriptor can strand a reader.
use std::{
    io::{self, ErrorKind, Read, Write},
    os::{fd::OwnedFd, unix::net::UnixStream},
    process::{Child, Command, Output, Stdio},
    thread,
    time::{Duration, Instant},
};

const STREAM_LIMIT: usize = 16 * 1024 * 1024;

fn channel() -> io::Result<(UnixStream, Stdio)> {
    let (parent, child) = UnixStream::pair()?;
    parent.set_nonblocking(true)?;
    Ok((parent, Stdio::from(OwnedFd::from(child))))
}

struct Running(Child);

impl Drop for Running {
    fn drop(&mut self) {
        // Child::kill is a no-op after try_wait has reaped the process.
        if self.0.try_wait().is_ok_and(|status| status.is_some()) {
            return;
        }
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn ready(result: io::Result<usize>) -> io::Result<Option<usize>> {
    match result {
        Err(err) if matches!(err.kind(), ErrorKind::WouldBlock | ErrorKind::Interrupted) => {
            Ok(None)
        }
        other => other.map(Some),
    }
}

fn drain(stream: &mut Option<UnixStream>, bytes: &mut Vec<u8>) -> io::Result<bool> {
    let Some(reader) = stream else {
        return Ok(false);
    };
    let mut buffer = [0; 32 * 1024];
    let Some(n) = ready(reader.read(&mut buffer))? else {
        return Ok(false);
    };
    if n == 0 {
        *stream = None;
    } else if bytes.len() + n > STREAM_LIMIT {
        return Err(io::Error::other("report command exceeded output limit"));
    } else {
        bytes.extend_from_slice(&buffer[..n]);
    }
    Ok(true)
}

pub(super) fn capture(
    mut command: Command,
    input: Option<&[u8]>,
    timeout: Duration,
) -> io::Result<Output> {
    let started = Instant::now();
    let (writer, stdin) = channel()?;
    let (out, stdout) = channel()?;
    let (err, stderr) = channel()?;
    let mut child = Running(command.stdin(stdin).stdout(stdout).stderr(stderr).spawn()?);
    drop(command); // Release parent copies of the child endpoints before reading.
    let mut pending = input.unwrap_or_default();
    let (mut out, mut err) = (Some(out), Some(err));
    let (mut stdout, mut stderr) = (Vec::new(), Vec::new());
    let mut writer = Some(writer);
    loop {
        if started.elapsed() >= timeout {
            return Err(ErrorKind::TimedOut.into());
        }
        let mut progress = drain(&mut out, &mut stdout)?;
        progress |= drain(&mut err, &mut stderr)?;
        if !pending.is_empty()
            && let Some(stream) = &mut writer
            && let Some(n) = ready(stream.write(pending))?
        {
            if n == 0 {
                return Err(ErrorKind::WriteZero.into());
            }
            pending = &pending[n..];
            progress = true;
        }
        if pending.is_empty() {
            writer = None;
        }
        if out.is_none()
            && err.is_none()
            && let Some(status) = child.0.try_wait()?
        {
            return Ok(Output {
                status,
                stdout,
                stderr,
            });
        }
        if !progress {
            thread::sleep(Duration::from_millis(2).min(timeout.saturating_sub(started.elapsed())));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn duplex_exceeds_kernel_buffers_and_closes_input() {
        let bytes = vec![b'x'; 1024 * 1024];
        let mut cmd = Command::new("/bin/sh");
        cmd.args(["-c", "head -c 1048576 /dev/zero >&2; cat; exit 7"]);
        let result = capture(cmd, Some(&bytes), Duration::from_secs(5)).unwrap();
        assert_eq!(result.status.code(), Some(7));
        assert_eq!(result.stdout, bytes);
        assert_eq!(result.stderr.len(), bytes.len());
    }

    #[test]
    fn undrained_input_and_continuous_output_cannot_disable_deadline() {
        for script in ["exec sleep 10", "while :; do echo a; done"] {
            let mut cmd = Command::new("/bin/sh");
            cmd.args(["-c", script]);
            let started = Instant::now();
            let result = capture(cmd, Some(&vec![1; 1024 * 1024]), Duration::from_millis(80));
            assert_eq!(result.unwrap_err().kind(), ErrorKind::TimedOut);
            assert!(started.elapsed() < Duration::from_secs(3));
        }
    }
}
