use std::{
    collections::{BTreeMap, BTreeSet},
    process::Command,
    time::Duration,
};

use super::*;

const LSOF_TIMEOUT: Duration = Duration::from_secs(2);

pub(crate) fn build_process_open_resources(
    pid: u32,
    limit: usize,
) -> Result<ProcessOpenResourcesReport, String> {
    validate_pid(pid)?;
    if !process_exists(pid) {
        return Err(format!("process {pid} is not visible to macOS right now"));
    }
    let native_fd_count = native_process_fd_count(pid);
    let output = run_lsof(&[
        "-nP".to_owned(),
        "-w".to_owned(),
        "-p".to_owned(),
        pid.to_string(),
    ])?;
    let mut resources = parse_lsof_resources(&output);
    let lsof_resource_count = resources.len();
    let socket_count = resources
        .iter()
        .filter(|resource| resource.is_socket)
        .count();
    let file_count = lsof_resource_count.saturating_sub(socket_count);
    resources.truncate(limit.max(1));
    Ok(ProcessOpenResourcesReport {
        captured_at_millis: current_unix_millis().unwrap_or_default(),
        pid,
        resource_count: lsof_resource_count,
        native_fd_count,
        returned: resources.len(),
        file_count,
        socket_count,
        resources,
    })
}

pub fn process_open_resources_json(pid: u32, limit: usize) -> Result<String, String> {
    let report = build_process_open_resources(pid, limit)?;
    serde_json::to_string(&report).map_err(|error| error.to_string())
}

/// Defensive cap on holders returned for one reverse lookup.
const MAX_HOLDERS: usize = 200;

struct LsofColumns<'a> {
    command: &'a str,
    pid: u32,
    user: &'a str,
    fd: &'a str,
    resource_type: &'a str,
    device: &'a str,
    size_or_offset: &'a str,
    node: &'a str,
    name: String,
}

/// Reverse pivot: every process currently holding `port` (TCP or UDP).
pub(crate) fn build_resource_holders_by_port(port: u16) -> Result<ResourceHoldersReport, String> {
    if port == 0 {
        return Err("port must be between 1 and 65535".to_owned());
    }
    let output = run_lsof(&["-nP".to_owned(), "-w".to_owned(), format!("-i:{port}")])?;
    Ok(holders_report(format!(":{port}"), "port", &output))
}

/// Reverse pivot: every process currently holding the file at `path`.
pub(crate) fn build_resource_holders_by_file(path: &str) -> Result<ResourceHoldersReport, String> {
    let trimmed = path.trim();
    validate_lsof_path(trimmed)?;
    let output = run_lsof(&[
        "-nP".to_owned(),
        "-w".to_owned(),
        "--".to_owned(),
        trimmed.to_owned(),
    ])?;
    Ok(holders_report(trimmed.to_owned(), "file", &output))
}

pub(crate) fn build_resource_holders_by_files(
    paths: &[String],
) -> Result<BTreeMap<String, Vec<ResourceHolder>>, String> {
    let mut unique_paths = BTreeSet::new();
    for path in paths {
        let trimmed = path.trim();
        validate_lsof_path(trimmed)?;
        unique_paths.insert(trimmed.to_owned());
    }
    if unique_paths.is_empty() {
        return Ok(BTreeMap::new());
    }

    let mut args = vec!["-nP".to_owned(), "-w".to_owned(), "--".to_owned()];
    args.extend(unique_paths.iter().cloned());
    let output = run_lsof(&args)?;
    let holders = parse_lsof_holders(&output);
    let mut grouped = BTreeMap::<String, Vec<ResourceHolder>>::new();
    for holder in holders.into_iter().take(MAX_HOLDERS) {
        for path in &unique_paths {
            if lsof_name_matches_path(&holder.name, path) {
                grouped
                    .entry(path.clone())
                    .or_default()
                    .push(holder.clone());
            }
        }
    }
    Ok(grouped)
}

fn validate_lsof_path(path: &str) -> Result<(), String> {
    if path.is_empty() {
        return Err("file path must not be empty".to_owned());
    }
    // Args are passed to lsof directly (no shell), so injection isn't a concern;
    // still reject control characters and absurd lengths defensively.
    if path.len() > 4096 || path.chars().any(char::is_control) {
        return Err("file path is invalid".to_owned());
    }
    Ok(())
}

fn lsof_name_matches_path(name: &str, path: &str) -> bool {
    let name = name
        .split_once(" (")
        .map(|(prefix, _)| prefix)
        .unwrap_or(name)
        .trim_end_matches('/');
    let path = path.trim_end_matches('/');
    name == path
        || name
            .strip_prefix(path)
            .is_some_and(|suffix| suffix.starts_with('/'))
}

/// Build a holders report from raw lsof output, capping the list defensively.
fn holders_report(query: String, kind: &str, output: &str) -> ResourceHoldersReport {
    let mut holders = parse_lsof_holders(output);
    let holder_count = holders.len();
    holders.truncate(MAX_HOLDERS);
    ResourceHoldersReport {
        captured_at_millis: current_unix_millis().unwrap_or_default(),
        query,
        kind: kind.to_owned(),
        holder_count,
        returned: holders.len(),
        holders,
    }
}

/// Run `lsof` tolerating its non-zero exit when *nothing* matches: an empty
/// result is "no holders", not an error. Only a spawn failure is a real error.
/// (`run_os_command` treats any non-zero exit as failure, so it can't be reused
/// here — lsof exits 1 for the common "no open files found" case.)
fn run_lsof(args: &[String]) -> Result<String, String> {
    let mut cmd = Command::new("/usr/sbin/lsof");
    cmd.args(args);
    let output = crate::reports::command::capture(cmd, None, LSOF_TIMEOUT).map_err(|error| {
        if error.kind() == std::io::ErrorKind::TimedOut {
            format!("lsof timed out after {}ms", LSOF_TIMEOUT.as_millis())
        } else {
            format!("run lsof: {error}")
        }
    })?;
    let text = String::from_utf8(output.stdout)
        .map_err(|error| format!("read lsof output file: {error}"))?;
    if !output.status.success() && text.trim().is_empty() {
        return Ok(String::new());
    }
    Ok(text)
}

#[cfg(any(test, target_os = "macos"))]
fn fd_record_count(bytes: i32, record_size: usize, capacity: usize) -> Option<usize> {
    let bytes = usize::try_from(bytes).ok()?;
    let count = bytes.checked_div(record_size)?;
    (count > 0 && count <= capacity && bytes.is_multiple_of(record_size)).then_some(count)
}

#[cfg(target_os = "macos")]
fn native_process_fd_count(pid: u32) -> Option<usize> {
    let pid = i32::try_from(pid).ok()?;
    let record_size = std::mem::size_of::<libc::proc_fdinfo>();
    let flavor = libc::PROC_PIDLISTFDS;
    // SAFETY: PROC_PIDLISTFDS accepts a null buffer with size zero as
    // a size query. No descriptor or memory ownership is transferred.
    let required_bytes = unsafe { libc::proc_pidinfo(pid, flavor, 0, std::ptr::null_mut(), 0) };
    let capacity = fd_record_count(required_bytes, record_size, 200_000)?;
    let mut fds = vec![
        libc::proc_fdinfo {
            proc_fd: 0,
            proc_fdtype: 0,
        };
        capacity
    ];
    let buffer_size = i32::try_from(std::mem::size_of_val(fds.as_slice())).ok()?;
    // SAFETY: fds is an aligned array of Darwin proc_fdinfo records with
    // integer fields. proc_pidinfo writes synchronously to that exclusive
    // buffer, bounded by its actual byte size even if the FD list grew.
    let returned_bytes =
        unsafe { libc::proc_pidinfo(pid, flavor, 0, fds.as_mut_ptr().cast(), buffer_size) };
    fd_record_count(returned_bytes, record_size, capacity)
}

#[cfg(not(target_os = "macos"))]
fn native_process_fd_count(_pid: u32) -> Option<usize> {
    None
}

pub(crate) fn parse_lsof_holders(output: &str) -> Vec<ResourceHolder> {
    output
        .lines()
        .skip(1) // header: COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME
        .filter_map(parse_lsof_holder_line)
        .collect()
}

pub(crate) fn parse_lsof_holder_line(line: &str) -> Option<ResourceHolder> {
    let columns = parse_lsof_columns(line)?;
    Some(ResourceHolder {
        pid: columns.pid,
        command: columns.command.to_owned(),
        user: columns.user.to_owned(),
        fd: columns.fd.to_owned(),
        resource_type: columns.resource_type.to_owned(),
        name: columns.name,
    })
}

pub fn resource_holders_by_port_json(port: u16) -> Result<String, String> {
    let report = build_resource_holders_by_port(port)?;
    serde_json::to_string(&report).map_err(|error| error.to_string())
}

pub fn resource_holders_by_file_json(path: &str) -> Result<String, String> {
    let report = build_resource_holders_by_file(path)?;
    serde_json::to_string(&report).map_err(|error| error.to_string())
}

pub(crate) fn parse_lsof_resources(output: &str) -> Vec<ProcessOpenResource> {
    output
        .lines()
        .skip(1)
        .filter_map(parse_lsof_resource_line)
        .collect()
}

pub(crate) fn parse_lsof_resource_line(line: &str) -> Option<ProcessOpenResource> {
    let columns = parse_lsof_columns(line)?;
    let resource_type = columns.resource_type.to_owned();
    let name = columns.name;
    let detail = Some(format!(
        "{} {} {}",
        columns.device, columns.size_or_offset, columns.node
    ));
    let is_socket = matches!(resource_type.as_str(), "IPv4" | "IPv6" | "unix")
        || name.contains("TCP ")
        || name.contains("UDP ")
        || name.contains("->");
    Some(ProcessOpenResource {
        fd: columns.fd.to_owned(),
        resource_type,
        name,
        detail,
        is_socket,
    })
}

fn parse_lsof_columns(line: &str) -> Option<LsofColumns<'_>> {
    let parts = line.split_whitespace().collect::<Vec<_>>();
    if parts.len() < 9 {
        return None;
    }
    Some(LsofColumns {
        command: parts[0],
        pid: parts[1].parse::<u32>().ok()?,
        user: parts[2],
        fd: parts[3],
        resource_type: parts[4],
        device: parts[5],
        size_or_offset: parts[6],
        node: parts[7],
        name: parts[8..].join(" "),
    })
}

#[test]
fn fd_counts_require_whole_records_within_the_supplied_buffer() {
    for bytes in [-1, 0, 7, 9, 17, 24] {
        assert_eq!(fd_record_count(bytes, 8, 2), None);
    }
    assert_eq!(fd_record_count(8, 8, 2), Some(1));
    assert_eq!(fd_record_count(16, 8, 2), Some(2));
    assert_eq!(fd_record_count(1_600_000, 8, 200_000), Some(200_000));
    assert_eq!(fd_record_count(1_600_008, 8, 200_000), None);
}
