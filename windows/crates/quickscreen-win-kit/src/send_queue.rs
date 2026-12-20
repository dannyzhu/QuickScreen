use std::collections::VecDeque;
use std::sync::{Arc, Mutex};

use tokio::runtime::Handle as TokioHandle;
use tokio::task::JoinHandle;

use crate::traits::{CastTransport, EncodedAudioPacket, EncodedVideoFrame};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ActiveCaptureToken {
    pub op_id: u64,
    pub generation: u64,
}

#[derive(Clone, Default)]
pub struct ActiveCaptureTokenBox {
    inner: Arc<Mutex<Option<ActiveCaptureToken>>>,
}

impl ActiveCaptureTokenBox {
    pub fn new(initial: Option<ActiveCaptureToken>) -> Self {
        Self {
            inner: Arc::new(Mutex::new(initial)),
        }
    }

    pub fn get(&self) -> Option<ActiveCaptureToken> {
        *self.inner.lock().unwrap()
    }

    pub fn set(&self, token: Option<ActiveCaptureToken>) {
        *self.inner.lock().unwrap() = token;
    }

    pub fn matches(&self, token: ActiveCaptureToken) -> bool {
        *self.inner.lock().unwrap() == Some(token)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct MediaSendQueueStats {
    pub dropped_video_frames: u64,
    pub dropped_audio_packets: u64,
}

enum QueueItem {
    Video(EncodedVideoFrame, Option<ActiveCaptureToken>),
    Audio(EncodedAudioPacket, Option<ActiveCaptureToken>),
}

struct QueueInner {
    generation: u64,
    video_queue: VecDeque<(EncodedVideoFrame, Option<ActiveCaptureToken>)>,
    audio_queue: VecDeque<(EncodedAudioPacket, Option<ActiveCaptureToken>)>,
    is_draining: bool,
    drain_task: Option<JoinHandle<()>>,
    dropped_video_frames: u64,
    dropped_audio_packets: u64,
    is_closed: bool,
    awaiting_idr: Option<std::time::Instant>,
}

/// Bounded, strictly-ordered media send queue preventing unbounded task spawning
/// under network backpressure.
///
/// Default capacities:
/// - Video: up to 8 frames. Overflow invalidates the dependent frames until a new IDR.
/// - Audio: max 32 packets (drops oldest packet when full)
pub struct MediaSendQueue {
    pub max_video_frames: usize,
    pub max_audio_packets: usize,
    transport: Arc<dyn CastTransport>,
    active_token_box: Option<ActiveCaptureTokenBox>,
    on_video_frame_dropped: Arc<dyn Fn() + Send + Sync>,
    rt_handle: Mutex<Option<TokioHandle>>,
    inner: Mutex<QueueInner>,
}

impl MediaSendQueue {
    pub fn new(
        transport: Arc<dyn CastTransport>,
        max_video_frames: usize,
        max_audio_packets: usize,
        active_token_box: Option<ActiveCaptureTokenBox>,
        on_video_frame_dropped: Arc<dyn Fn() + Send + Sync>,
    ) -> Arc<Self> {
        Arc::new(Self {
            max_video_frames: max_video_frames.max(1),
            max_audio_packets: max_audio_packets.max(1),
            transport,
            active_token_box,
            on_video_frame_dropped,
            rt_handle: Mutex::new(TokioHandle::try_current().ok()),
            inner: Mutex::new(QueueInner {
                generation: 0,
                video_queue: VecDeque::with_capacity(max_video_frames.max(1)),
                audio_queue: VecDeque::with_capacity(max_audio_packets.max(1)),
                is_draining: false,
                drain_task: None,
                dropped_video_frames: 0,
                dropped_audio_packets: 0,
                is_closed: false,
                awaiting_idr: None,
            }),
        })
    }

    /// Binds a Tokio runtime handle so `enqueue_video` / `enqueue_audio` can safely spawn the
    /// async drain loop even when invoked from plain OS capture threads (`std::thread::spawn`).
    pub fn bind_runtime(&self, handle: TokioHandle) {
        *self.rt_handle.lock().unwrap() = Some(handle);
    }

    fn refresh_runtime_handle_if_present(&self) {
        if let Ok(current) = TokioHandle::try_current() {
            *self.rt_handle.lock().unwrap() = Some(current);
        }
    }

    pub fn stats(&self) -> MediaSendQueueStats {
        let guard = self.inner.lock().unwrap();
        MediaSendQueueStats {
            dropped_video_frames: guard.dropped_video_frames,
            dropped_audio_packets: guard.dropped_audio_packets,
        }
    }

    /// Backpressure before GPU readback, conversion and encoding. A skipped
    /// source frame never becomes a reference and cannot corrupt the GOP.
    pub fn video_backlogged(&self) -> bool {
        let g = self.inner.lock().unwrap();
        g.video_queue.iter().filter(|(f, _)| !f.is_codec_config).count() >= 2
            || g.video_queue.iter().any(|(f, _)| {
                !f.is_codec_config && f.encoded_at.is_some_and(|at| at.elapsed().as_millis() >= 80)
            })
    }

    pub fn enqueue_video(
        self: &Arc<Self>,
        mut frame: EncodedVideoFrame,
        token: Option<ActiveCaptureToken>,
    ) {
        if let (Some(tok), Some(box_ref)) = (token, &self.active_token_box) {
            if !box_ref.matches(tok) {
                return;
            }
        }

        let mut did_drop = false;
        let mut start_gen = None;

        {
            let mut guard = self.inner.lock().unwrap();
            if guard.is_closed {
                return;
            }
            if guard.video_queue.len() >= self.max_video_frames {
                // Never follow a discarded reference with dependent P/B frames.
                // Retain only the latest parameter sets for this generation.
                let before = guard.video_queue.len();
                let csd = guard.video_queue.drain(..).rev().find(|(f,t)| {
                    !frame.is_codec_config && f.is_codec_config && *t == token && f.codec == frame.codec
                });
                if let Some(csd) = csd {
                    guard.video_queue.push_back(csd);
                }
                guard.dropped_video_frames += (before - guard.video_queue.len()) as u64;
                if !frame.is_keyframe && guard.awaiting_idr.is_none() {
                    guard.awaiting_idr = Some(std::time::Instant::now());
                    did_drop = true;
                }
            }
            if frame.is_keyframe && !frame.is_codec_config {
                guard.awaiting_idr = None;
            } else if !frame.is_codec_config {
                if let Some(last) = guard.awaiting_idr {
                    guard.dropped_video_frames += 1;
                    // Retry a missed request, but never force an IDR on every dropped frame.
                    if did_drop || last.elapsed() >= std::time::Duration::from_millis(500) {
                        guard.awaiting_idr = Some(std::time::Instant::now());
                        drop(guard);
                        (self.on_video_frame_dropped)();
                    }
                    return;
                }
            }
            frame.timing.queue_drops = guard.dropped_video_frames;
            guard.video_queue.push_back((frame, token));
            if !guard.is_draining {
                guard.is_draining = true;
                start_gen = Some(guard.generation);
            }
        }

        if did_drop {
            (self.on_video_frame_dropped)();
        }
        if let Some(gen) = start_gen {
            self.start_drain_loop(gen);
        }
    }

    pub fn enqueue_audio(
        self: &Arc<Self>,
        packet: EncodedAudioPacket,
        token: Option<ActiveCaptureToken>,
    ) {
        if let (Some(tok), Some(box_ref)) = (token, &self.active_token_box) {
            if !box_ref.matches(tok) {
                return;
            }
        }

        let mut start_gen = None;
        {
            let mut guard = self.inner.lock().unwrap();
            if guard.is_closed {
                return;
            }
            if guard.audio_queue.len() >= self.max_audio_packets {
                guard.audio_queue.pop_front();
                guard.dropped_audio_packets += 1;
            }
            guard.audio_queue.push_back((packet, token));
            if !guard.is_draining {
                guard.is_draining = true;
                start_gen = Some(guard.generation);
            }
        }

        if let Some(gen) = start_gen {
            self.start_drain_loop(gen);
        }
    }

    pub fn clear_pending_audio(&self) {
        self.inner.lock().unwrap().audio_queue.clear();
    }

    pub fn reset(&self, reset_stats: bool) {
        self.refresh_runtime_handle_if_present();
        let prev_task = {
            let mut guard = self.inner.lock().unwrap();
            guard.generation = guard.generation.wrapping_add(1);
            guard.video_queue.clear();
            guard.awaiting_idr = None;
            guard.audio_queue.clear();
            guard.is_draining = false;
            guard.is_closed = false;
            if reset_stats {
                guard.dropped_video_frames = 0;
                guard.dropped_audio_packets = 0;
            }
            guard.drain_task.take()
        };
        if let Some(task) = prev_task {
            task.abort();
        }
    }

    pub fn close(&self) {
        let prev_task = {
            let mut guard = self.inner.lock().unwrap();
            guard.generation = guard.generation.wrapping_add(1);
            guard.is_closed = true;
            guard.video_queue.clear();
            guard.awaiting_idr = None;
            guard.audio_queue.clear();
            guard.is_draining = false;
            guard.drain_task.take()
        };
        if let Some(task) = prev_task {
            task.abort();
        }
    }

    fn start_drain_loop(self: &Arc<Self>, expected_gen: u64) {
        let rt_handle = TokioHandle::try_current()
            .ok()
            .or_else(|| self.rt_handle.lock().unwrap().clone());
        let Some(rt_handle) = rt_handle else {
            let mut guard = self.inner.lock().unwrap();
            if guard.generation == expected_gen {
                guard.is_draining = false;
            }
            return;
        };

        let queue = Arc::clone(self);
        let handle = rt_handle.spawn(async move {
            loop {
                let next_item = {
                    let mut guard = queue.inner.lock().unwrap();
                    if guard.generation != expected_gen || guard.is_closed {
                        guard.is_draining = false;
                        guard.drain_task = None;
                        return;
                    }
                    if let Some((pkt, tok)) = guard.audio_queue.pop_front() {
                        Some(QueueItem::Audio(pkt, tok))
                    } else if let Some((frame, tok)) = guard.video_queue.pop_front() {
                        Some(QueueItem::Video(frame, tok))
                    } else {
                        guard.is_draining = false;
                        guard.drain_task = None;
                        None
                    }
                };

                let Some(item) = next_item else {
                    return;
                };

                match item {
                    QueueItem::Video(frame, token) => {
                        if let (Some(tok), Some(box_ref)) = (token, &queue.active_token_box) {
                            if !box_ref.matches(tok) {
                                continue;
                            }
                        }
                        queue.transport.send_video_frame(&frame).await;
                    }
                    QueueItem::Audio(packet, token) => {
                        if let (Some(tok), Some(box_ref)) = (token, &queue.active_token_box) {
                            if !box_ref.matches(tok) {
                                continue;
                            }
                        }
                        queue.transport.send_audio_packet(&packet).await;
                    }
                }
            }
        });

        let mut guard = self.inner.lock().unwrap();
        if guard.generation == expected_gen && guard.is_draining && !guard.is_closed {
            guard.drain_task = Some(handle);
        } else {
            handle.abort();
        }
    }
}

impl Drop for MediaSendQueue {
    fn drop(&mut self) {
        self.close();
    }
}
