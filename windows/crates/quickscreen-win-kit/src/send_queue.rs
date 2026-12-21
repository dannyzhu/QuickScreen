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

#[derive(Clone, Copy)]
enum Lane {
    Video,
    Audio,
}

#[derive(Default)]
struct Drain {
    generation: u64,
    task: Option<JoinHandle<()>>,
}

impl Drain {
    fn cancel(&mut self) {
        self.generation = self.generation.wrapping_add(1);
        if let Some(task) = self.task.take() {
            task.abort();
        }
    }
}

struct QueueInner {
    video_queue: VecDeque<(EncodedVideoFrame, Option<ActiveCaptureToken>)>,
    audio_queue: VecDeque<(EncodedAudioPacket, Option<ActiveCaptureToken>)>,
    video: Drain,
    audio: Drain,
    dropped_video_frames: u64,
    dropped_audio_packets: u64,
    is_closed: bool,
    awaiting_idr: Option<std::time::Instant>,
}

/// Each bounded FIFO has one writer. A blocked video write never holds up audio.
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
                video_queue: VecDeque::with_capacity(max_video_frames.max(1)),
                audio_queue: VecDeque::with_capacity(max_audio_packets.max(1)),
                video: Drain::default(),
                audio: Drain::default(),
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
            self.start_drain(&mut guard.video, Lane::Video);
        }

        if did_drop {
            (self.on_video_frame_dropped)();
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
            self.start_drain(&mut guard.audio, Lane::Audio);
        }

    }

    pub fn clear_pending_video(&self) {
        let mut guard = self.inner.lock().unwrap();
        guard.video.cancel();
        guard.video_queue.clear();
        guard.awaiting_idr = None;
    }

    pub fn clear_pending_audio(&self) {
        let mut guard = self.inner.lock().unwrap();
        guard.audio_queue.clear();
        guard.audio.cancel();
    }

    pub fn reset(&self, reset_stats: bool) {
        self.refresh_runtime_handle_if_present();
        self.stop_drains(false, reset_stats);
    }

    pub fn close(&self) {
        self.stop_drains(true, false);
    }

    fn stop_drains(&self, closed: bool, reset_stats: bool) {
        let mut guard = self.inner.lock().unwrap();
        guard.is_closed = closed;
        guard.video.cancel();
        guard.audio.cancel();
        guard.video_queue.clear();
        guard.audio_queue.clear();
        guard.awaiting_idr = None;
        if reset_stats {
            guard.dropped_video_frames = 0;
            guard.dropped_audio_packets = 0;
        }
    }

    // Install the handle while the enqueue lock is still held, so an old
    // task cannot overwrite a newer writer after draining a single item.
    fn start_drain(self: &Arc<Self>, drain: &mut Drain, lane: Lane) {
        if drain.task.is_some() {
            return;
        }
        let Some(runtime) = TokioHandle::try_current()
            .ok()
            .or_else(|| self.rt_handle.lock().unwrap().clone())
        else { return; };
        let generation = drain.generation;
        let queue = Arc::clone(self);
        drain.task = Some(runtime.spawn(async move {
            loop {
                let item = {
                    let mut guard = queue.inner.lock().unwrap();
                    if guard.is_closed { return; }
                    match lane {
                        Lane::Video if guard.video.generation == generation => {
                            let Some((frame, token)) = guard.video_queue.pop_front() else {
                                guard.video.task = None;
                                return;
                            };
                            QueueItem::Video(frame, token)
                        }
                        Lane::Audio if guard.audio.generation == generation => {
                            let Some((packet, token)) = guard.audio_queue.pop_front() else {
                                guard.audio.task = None;
                                return;
                            };
                            QueueItem::Audio(packet, token)
                        }
                        _ => return,
                    }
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
        }));
    }
}

impl Drop for MediaSendQueue {
    fn drop(&mut self) {
        self.close();
    }
}
