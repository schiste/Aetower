use std::sync::{Mutex, PoisonError, RwLock, RwLockReadGuard};

use aetower_core::Engine;

/// Subsystems already synchronize their own state. The outer lock keeps the
/// engine alive for each operation and reserves exclusive access for shutdown.
pub(super) struct EngineAccess {
    engine: RwLock<Engine>,
    effects: Mutex<()>,
}

impl EngineAccess {
    pub(super) fn new(engine: Engine) -> Self {
        Self {
            engine: RwLock::new(engine),
            effects: Mutex::new(()),
        }
    }

    pub(super) fn read(&self) -> Result<RwLockReadGuard<'_, Engine>, String> {
        self.engine.read().map_err(poisoned)
    }

    /// Keep configuration, commands and observations ordered across UI and
    /// MCP callers. Never queue for the effects lock while holding a reader.
    pub(super) fn with_effect<T>(&self, action: impl FnOnce(&Engine) -> T) -> Result<T, String> {
        // This token carries no engine state. A panicking command must not
        // prevent later changes such as disabling telemetry or revoking consent.
        let _order = self.effects.lock().unwrap_or_else(PoisonError::into_inner);
        let engine = self.read()?;
        Ok(action(&engine))
    }

    pub(super) fn update(&self, action: impl FnOnce(&Engine)) {
        if let Err(error) = self.with_effect(action) {
            // The diagnostics store is behind the same unavailable guard.
            eprintln!("aetower-ffi: skipped engine update: {error}");
        }
    }

    pub(super) fn command(&self, action: impl FnOnce(&Engine) -> Result<(), String>) -> String {
        self.with_effect(action).flatten().err().unwrap_or_default()
    }

    pub(super) fn stop(&self) {
        // Even a poisoned guard must allow cleanup of outstanding workers.
        self.engine
            .write()
            .unwrap_or_else(PoisonError::into_inner)
            .stop();
    }
}

fn poisoned<T>(_: PoisonError<T>) -> String {
    "engine lock poisoned".to_owned()
}

#[cfg(test)]
mod tests;
