//! Bounded report subprocesses. Drive all three streams on the calling thread:
//! neither a blocked writer nor an inherited descriptor can strand a reader.
use std::{
    io::{self, ErrorKind, Read, Write},
    os::{
        fd::{AsRawFd, OwnedFd},
        unix::net::UnixStream,
    },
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

// A fixed sleep per stalled exchange can exhaust a short deadline when
// the kernel buffers are small, even if the child is continuously working.
fn wait_for_io(
    writer: Option<&UnixStream>,
    out: Option<&UnixStream>,
    err: Option<&UnixStream>,
    remaining: Duration,
) -> io::Result<()> {
    let mut fds = [libc::pollfd {
        fd: -1,
        events: 0,
        revents: 0,
    }; 3];
    let mut count = 0;
    for (stream, interest) in [
        (out, libc::POLLIN),
        (err, libc::POLLIN),
        (writer, libc::POLLOUT),
    ] {
        if let Some(stream) = stream {
            fds[count].fd = stream.as_raw_fd();
            fds[count].events = interest;
            count += 1;
        }
    }
    if count == 0 {
        // Only child exit remains. No live stream can make progress.
        thread::sleep(remaining.min(Duration::from_millis(2)));
        return Ok(());
    }
    let millis = remaining.as_millis().min(i32::MAX as u128) as i32;
    // SAFETY: All descriptors are borrowed until poll returns and the
    // exclusive array holds exactly count initialized entries in its prefix.
    let result = unsafe { libc::poll(fds.as_mut_ptr(), count as libc::nfds_t, millis) };
    if result < 0 {
        let error = io::Error::last_os_error();
        if error.kind() != ErrorKind::Interrupted {
            return Err(error);
        }
    }
    Ok(())
}

pub(super) fn capture(
    command: Command,
    input: Option<&[u8]>,
    timeout: Duration,
) -> io::Result<Output> {
    capture_with_channels(command, input, timeout, channel)
}

fn capture_with_channels(
    mut command: Command,
    input: Option<&[u8]>,
    timeout: Duration,
    channel: impl Fn() -> io::Result<(UnixStream, Stdio)>,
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
            wait_for_io(
                writer.as_ref(),
                out.as_ref(),
                err.as_ref(),
                timeout.saturating_sub(started.elapsed()),
            )?;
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
    fn short_buffers_still_allow_a_full_duplex_exchange() -> io::Result<()> {
        let bytes = format!("{}\n", "x".repeat(140)).repeat(4096);
        // Mimic check-ignore's per-record flush without a shell read loop
        // making one syscall per byte on machines under load.
        let mut echo = Command::new("/usr/bin/awk");
        echo.arg("{ print; fflush() }");
        let result = capture_with_channels(
            echo,
            Some(bytes.as_bytes()),
            Duration::from_millis(650),
            || {
                let (parent, child) = UnixStream::pair()?;
                for stream in [&parent, &child] {
                    let size = 2048_i32;
                    // SAFETY: Each socket is open. SO_SNDBUF reads a live,
                    // aligned int of the indicated byte size during the call.
                    let rc = unsafe {
                        libc::setsockopt(
                            stream.as_raw_fd(),
                            libc::SOL_SOCKET,
                            libc::SO_SNDBUF,
                            std::ptr::from_ref(&size).cast(),
                            std::mem::size_of_val(&size) as libc::socklen_t,
                        )
                    };
                    if rc != 0 {
                        return Err(io::Error::last_os_error());
                    }
                }
                parent.set_nonblocking(true)?;
                Ok((parent, Stdio::from(OwnedFd::from(child))))
            },
        )?;
        assert!(result.status.success());
        assert_eq!(result.stdout.len(), bytes.len());
        assert_eq!(result.stdout, bytes.as_bytes());
        Ok(())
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
