//! Decode Chromium DevTools Protocol results only after correlating the command.
use serde::{Deserialize, de::DeserializeOwned};

use super::ChromiumMetrics;

#[derive(Deserialize)]
struct MessageId {
    id: Option<u64>,
}

#[derive(Deserialize)]
struct Reply<T> {
    result: T,
    error: Option<serde::de::IgnoredAny>,
}

pub(super) fn decode<T: DeserializeOwned>(text: &str, expected: u64) -> Result<Option<T>, String> {
    // Events have no id. Replies to other commands may have unrelated result shapes.
    let header: MessageId = serde_json::from_str(text).map_err(|_| "invalid CDP message")?;
    if header.id != Some(expected) {
        return Ok(None);
    }
    let reply: Reply<T> = serde_json::from_str(text)
        .map_err(|_| format!("missing or invalid result for CDP command {expected}"))?;
    if reply.error.is_some() {
        return Err(format!("CDP command {expected} failed"));
    }
    Ok(Some(reply.result))
}

#[derive(Deserialize)]
pub(super) struct Enabled {}

#[derive(Deserialize)]
pub(super) struct Performance {
    metrics: Vec<Metric>,
}

#[derive(Deserialize)]
struct Metric {
    name: String,
    value: f64,
}

#[derive(Deserialize)]
pub(super) struct Evaluation {
    result: NetworkBytes,
}

#[derive(Deserialize)]
struct NetworkBytes {
    value: u64,
}

impl Performance {
    pub(super) fn snapshot(self, evaluation: Evaluation) -> Result<ChromiumMetrics, String> {
        // Chromium versions expose different counter sets. Absence of one
        // counter is supported, while malformed readings must fail the sample.
        let metric = |name| {
            self.metrics
                .iter()
                .find(|item| item.name == name)
                .map_or(0.0, |item| item.value)
        };
        let count = |name| {
            let value = metric(name);
            if !(0.0..(u64::MAX as f64)).contains(&value) || value.fract() != 0.0 {
                return Err(format!("invalid CDP counter {name}"));
            }
            Ok(value as u64)
        };
        let duration = metric("TaskDuration");
        if duration < 0.0 {
            return Err("invalid CDP task duration".to_owned());
        }
        Ok(ChromiumMetrics {
            js_heap_used_bytes: count("JSHeapUsedSize")?,
            js_heap_total_bytes: count("JSHeapTotalSize")?,
            dom_nodes: count("Nodes")?,
            documents: count("Documents")?,
            frames: count("Frames")?,
            task_duration_seconds: duration,
            network_bytes: evaluation.result.value,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_matching_replies_supply_values() {
        assert!(
            decode::<Enabled>(r#"{"method":"Debugger.paused"}"#, 1)
                .unwrap()
                .is_none()
        );
        assert!(
            decode::<Performance>(r#"{"id":1,"result":{}}"#, 2)
                .unwrap()
                .is_none()
        );
        assert!(
            decode::<Enabled>(r#"{"id":1,"result":{}}"#, 1)
                .unwrap()
                .is_some()
        );
        let reply = decode::<Performance>(r#"{"id":2,"result":{"metrics":[{"name":"Nodes","value":7},{"name":"TaskDuration","value":0.5}]}}"#, 2).unwrap().unwrap();
        let evaluation = decode::<Evaluation>(
            r#"{"id":3,"result":{"result":{"type":"number","value":12}}}"#,
            3,
        )
        .unwrap()
        .unwrap();
        let snapshot = reply.snapshot(evaluation).unwrap();
        assert_eq!(snapshot.dom_nodes, 7);
        assert_eq!(snapshot.documents, 0);
        assert_eq!(snapshot.task_duration_seconds, 0.5);
        assert_eq!(snapshot.network_bytes, 12);
    }

    #[test]
    fn counters_do_not_truncate_or_saturate_invalid_values() {
        for value in [-1.0, 0.25, 1e25] {
            let perf = Performance {
                metrics: vec![Metric {
                    name: "Nodes".to_owned(),
                    value,
                }],
            };
            assert!(
                perf.snapshot(Evaluation {
                    result: NetworkBytes { value: 0 }
                })
                .is_err()
            );
        }
    }

    #[test]
    fn invalid_or_error_results_are_not_zero_samples() {
        for payload in [
            r#"{"id":true,"result":{}}"#,
            r#"{"id":2,"error":{"code":-32601}}"#,
            r#"{"id":2,"result":{"metrics":[]},"error":{"code":-32601}}"#,
            r#"{"id":2,"result":{"metrics":[{"name":"Nodes","value":"7"}]}}"#,
        ] {
            assert!(decode::<Performance>(payload, 2).is_err());
        }
        for payload in [
            r#"{"id":3,"result":{"result":{"value":-1}}}"#,
            r#"{"id":3,"result":{"result":{"type":"undefined"}}}"#,
        ] {
            assert!(decode::<Evaluation>(payload, 3).is_err());
        }
    }
}
