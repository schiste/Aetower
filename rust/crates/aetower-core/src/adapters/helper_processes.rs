use super::{EntitySnapshot, Path, PrivilegedProcessSample};
use std::collections::HashMap;

/// Prepared once per helper response. Indices always refer to the original
/// sample order: an earlier substring hit wins even over an exact executable.
#[derive(Debug)]
pub(super) struct HelperProcesses {
    pub(super) processes: Vec<PrivilegedProcessSample>,
    names: Vec<String>,
    executables: HashMap<String, usize>,
    short: Vec<usize>,
    prefixes: HashMap<[u8; 3], Vec<usize>>,
    fragments: HashMap<[u8; 3], Vec<usize>>,
}

impl HelperProcesses {
    pub(super) fn new(processes: Vec<PrivilegedProcessSample>) -> Self {
        let mut sample = Self {
            processes,
            names: Vec::new(),
            executables: HashMap::new(),
            short: Vec::new(),
            prefixes: HashMap::new(),
            fragments: HashMap::new(),
        };
        for (index, process) in sample.processes.iter().enumerate() {
            if let Some(executable) = process.executable_name.as_ref().filter(|s| !s.is_empty()) {
                sample
                    .executables
                    .entry(executable.to_ascii_lowercase())
                    .or_insert(index);
            }
            let name = process.process_name.to_ascii_lowercase();
            if let Some(prefix) = name.as_bytes().first_chunk::<3>() {
                sample.prefixes.entry(*prefix).or_default().push(index);
                for fragment in name.as_bytes().windows(3) {
                    let ids = sample
                        .fragments
                        .entry([fragment[0], fragment[1], fragment[2]])
                        .or_default();
                    if ids.last() != Some(&index) {
                        ids.push(index);
                    }
                }
            } else {
                sample.short.push(index);
            }
            sample.names.push(name);
        }
        sample
    }

    pub(super) fn matching(&self, entity: &EntitySnapshot) -> Option<&PrivilegedProcessSample> {
        let executable = entity
            .executable_path
            .as_deref()
            .and_then(|path| Path::new(path).file_name()?.to_str())
            .map(str::to_ascii_lowercase);
        self.find(
            &entity.display_name.to_ascii_lowercase(),
            executable.as_deref(),
            |a, b| a.contains(b) || b.contains(a),
        )
    }

    fn find(
        &self,
        display: &str,
        executable: Option<&str>,
        mut matches: impl FnMut(&str, &str) -> bool,
    ) -> Option<&PrivilegedProcessSample> {
        let mut best = executable
            .and_then(|key| self.executables.get(key).copied())
            .unwrap_or(self.names.len());
        let Some(prefix) = display.as_bytes().first_chunk::<3>() else {
            // Short names, including the empty substring, have no three-byte key.
            let index = self.names[..best]
                .iter()
                .position(|name| matches(display, name));
            return self.processes.get(index.unwrap_or(best));
        };
        // Whichever string is shorter, its prefix must occur in the longer
        // string. Check the full text only for those candidates. Windows are
        // bytes, never UTF-8 string slice offsets.
        let mut consider = |indices: &[usize]| {
            for &index in indices {
                if index >= best {
                    break;
                }
                if matches(display, &self.names[index]) {
                    best = index;
                    break;
                }
            }
        };
        consider(&self.short);
        if let Some(indices) = self.fragments.get(prefix) {
            consider(indices);
        }
        for fragment in display.as_bytes().windows(3) {
            if let Some(indices) = self.prefixes.get(fragment) {
                consider(indices);
            }
        }
        self.processes.get(best)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn process(pid: u32, name: &str, executable: Option<&str>) -> PrivilegedProcessSample {
        PrivilegedProcessSample {
            pid,
            process_name: name.to_owned(),
            executable_name: executable.map(str::to_owned),
            connections: vec![],
        }
    }

    #[test]
    fn helper_lookup_preserves_first_match_across_both_substring_directions() {
        let names = [
            "Tea", "CAFE", "猫🐈", "EA", "Be", "steam", "a", "", "zzzzzz", "Café",
        ];
        for shift in 0..names.len() {
            let input = names
                .iter()
                .cycle()
                .skip(shift)
                .take(names.len())
                .enumerate()
                .map(|(i, name)| process(i as u32, name, (i % 3 == 2).then_some("EXE")))
                .collect();
            let index = HelperProcesses::new(input);
            for name in names
                .iter()
                .chain(["Teapot", "Cat猫🐈", "CafÉ", "missing", "ZZZ"].iter())
            {
                for path in [None, Some("/tmp/exe"), Some("/tmp/NONE")] {
                    let entity = EntitySnapshot {
                        display_name: (*name).to_owned(),
                        executable_path: path.map(str::to_owned),
                        ..Default::default()
                    };
                    let expected = index.processes.iter().find(|p| {
                        let query = name.to_ascii_lowercase();
                        let candidate = p.process_name.to_ascii_lowercase();
                        query.contains(&candidate)
                            || candidate.contains(&query)
                            || (p.executable_name.is_some() && path == Some("/tmp/exe"))
                    });
                    assert_eq!(
                        index.matching(&entity).map(|p| p.pid),
                        expected.map(|p| p.pid)
                    );
                }
            }
        }
    }

    #[test]
    fn helper_lookup_rejects_unrelated_names_before_full_comparison() {
        let index = HelperProcesses::new(
            (0..10_000)
                .map(|i| process(i, &format!("client-{i}"), None))
                .collect(),
        );
        let mut comparisons = 0;
        let found = index.find("unrelated", None, |_, _| {
            comparisons += 1;
            false
        });
        assert!(found.is_none());
        assert_eq!(comparisons, 0);
    }
}
