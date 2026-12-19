use std::sync::{Arc, Mutex};
use std::time::Instant;

/// Monotonic session clock shared between video capture and audio capture so
/// delayed audio enablement stays aligned with video presentation timestamps.
#[derive(Clone)]
pub struct SessionMediaClock {
    now_provider: Arc<dyn Fn() -> u64 + Send + Sync>,
    origin_ns: Arc<Mutex<u64>>,
}

impl SessionMediaClock {
    pub fn new() -> Self {
        let start = Instant::now();
        Self::with_now_provider(move || start.elapsed().as_nanos() as u64)
    }

    pub fn with_now_provider<F>(now_provider: F) -> Self
    where
        F: Fn() -> u64 + Send + Sync + 'static,
    {
        let origin = now_provider();
        Self {
            now_provider: Arc::new(now_provider),
            origin_ns: Arc::new(Mutex::new(origin)),
        }
    }

    pub fn reset(&self) -> u64 {
        let now = (self.now_provider)();
        *self.origin_ns.lock().unwrap() = now;
        now
    }

    pub fn reset_to(&self, explicit_now_ns: u64) -> u64 {
        *self.origin_ns.lock().unwrap() = explicit_now_ns;
        explicit_now_ns
    }

    pub fn current_origin_ns(&self) -> u64 {
        *self.origin_ns.lock().unwrap()
    }

    pub fn pts_ms(&self) -> u32 {
        let now = (self.now_provider)();
        self.pts_ms_at(now)
    }

    pub fn pts_ms_at(&self, explicit_now_ns: u64) -> u32 {
        let origin = *self.origin_ns.lock().unwrap();
        if explicit_now_ns < origin {
            return 0;
        }
        ((explicit_now_ns - origin) / 1_000_000) as u32
    }
}

impl Default for SessionMediaClock {
    fn default() -> Self {
        Self::new()
    }
}
