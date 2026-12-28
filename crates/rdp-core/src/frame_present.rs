use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock, Weak};

use crate::framebuffer::{DirtyRect, Framebuffer, PublishedFramebuffer};

/// Presents a complete, tightly packed RGBA8888 frame.
pub trait FramePresentSink: Send + Sync {
    /// Returns whether the frame was presented directly (or accepted for async presentation).
    fn present_rgba(
        &self,
        session_id: u64,
        width: u16,
        height: u16,
        rgba: &[u8],
        dirty: &[DirtyRect],
    ) -> bool;

    /// Returns true when the sink retains its own copy of the latest presented frame,
    /// allowing `ActiveFramebuffer` to skip redundant copies into `PublishedFramebuffer`.
    fn retains_latest_frame(&self) -> bool {
        false
    }

    /// Returns a copy of the latest frame retained by this sink, if any.
    fn latest_frame(&self) -> Option<(u16, u16, Vec<u8>)> {
        None
    }

    /// Clears any retained frame when the owning session ends.
    fn clear_latest_frame(&self) {}
}

struct Presentation {
    sink: Option<Arc<dyn FramePresentSink>>,
    latest: Weak<RwLock<PublishedFramebuffer>>,
    session_id: Option<u64>,
}

static NEXT_SESSION_ID: AtomicU64 = AtomicU64::new(1);

static PRESENTATION: Mutex<Presentation> = Mutex::new(Presentation {
    sink: None,
    latest: Weak::new(),
    session_id: None,
});

/// Returns a monotonically increasing identifier for the currently active session, if any.
pub fn active_session_id() -> Option<u64> {
    let presentation = PRESENTATION.lock().unwrap();
    if presentation.latest.strong_count() > 0 {
        presentation.session_id
    } else {
        None
    }
}

pub fn set_global_frame_present_sink(sink: Option<Arc<dyn FramePresentSink>>) {
    let is_detaching = sink.is_none();
    let (previous, active_fb) = {
        let mut presentation = PRESENTATION.lock().unwrap();
        let previous = std::mem::replace(&mut presentation.sink, sink);
        let active_fb = if is_detaching {
            presentation.latest.upgrade()
        } else {
            None
        };
        (previous, active_fb)
    };
    if let (Some(prev), Some(fb_arc)) = (previous.as_ref(), active_fb)
        && prev.retains_latest_frame()
        && let Some((w, h, rgba)) = prev.latest_frame()
        && let Ok(mut fb) = fb_arc.write()
    {
        // Sync the last retained direct frame so an immediate software fallback
        // (e.g. resizeTexture failure on a static desktop) does not render black.
        fb.commit_full_if_unready(w, h, &rgba);
    }
    drop(previous);
}

pub fn get_global_frame_present_sink() -> Option<Arc<dyn FramePresentSink>> {
    PRESENTATION.lock().unwrap().sink.clone()
}

/// Returns the retained direct frame for a specific session framebuffer, if attached.
pub(crate) fn retained_frame_for(
    framebuffer: &Arc<RwLock<PublishedFramebuffer>>,
) -> Option<(u16, u16, Vec<u8>)> {
    let sink = {
        let presentation = PRESENTATION.lock().unwrap();
        let latest = presentation.latest.upgrade()?;
        if !Arc::ptr_eq(&latest, framebuffer) {
            return None;
        }
        presentation.sink.clone()?
    };
    if sink.retains_latest_frame() {
        sink.latest_frame()
    } else {
        None
    }
}

/// Copies the latest published frame from the active session for a newly attached surface.
pub fn latest_published_frame() -> Option<(u16, u16, Vec<u8>)> {
    let (sink, framebuffer) = {
        let presentation = PRESENTATION.lock().unwrap();
        (presentation.sink.clone(), presentation.latest.upgrade()?)
    };
    if let Some(sink) = sink
        && sink.retains_latest_frame()
        && let Some(frame) = sink.latest_frame()
    {
        return Some(frame);
    }
    let framebuffer = framebuffer.read().ok()?;
    if !framebuffer.is_ready() {
        return None;
    }
    Some((
        framebuffer.width(),
        framebuffer.height(),
        framebuffer.data().to_vec(),
    ))
}

/// Tracks a publication source for the lifetime of the session task.
pub(crate) struct ActiveFramebuffer {
    pub(crate) framebuffer: Arc<RwLock<PublishedFramebuffer>>,
    session_id: u64,
}

impl ActiveFramebuffer {
    pub(crate) fn new(framebuffer: Arc<RwLock<PublishedFramebuffer>>) -> Self {
        let session_id = NEXT_SESSION_ID.fetch_add(1, Ordering::Relaxed);
        {
            let mut presentation = PRESENTATION.lock().unwrap();
            presentation.latest = Arc::downgrade(&framebuffer);
            presentation.session_id = Some(session_id);
        }
        Self {
            framebuffer,
            session_id,
        }
    }

    #[allow(dead_code)]
    pub(crate) fn session_id(&self) -> u64 {
        self.session_id
    }

    pub(crate) fn publish(
        &self,
        decoded: &Framebuffer,
        dirty: &[DirtyRect],
    ) -> (Option<DirtyRect>, bool) {
        let sink = {
            let mut presentation = PRESENTATION.lock().unwrap();
            let same_session = presentation.session_id == Some(self.session_id)
                && std::ptr::eq(presentation.latest.as_ptr(), Arc::as_ptr(&self.framebuffer));
            if !same_session {
                presentation.latest = Arc::downgrade(&self.framebuffer);
                presentation.session_id = Some(self.session_id);
            }
            presentation.sink.clone()
        };

        if let Some(ref sink) = sink
            && sink.retains_latest_frame()
        {
            let w = decoded.width();
            let h = decoded.height();
            // Mark the fallback buffer unready BEFORE handing the frame to the sink so a
            // concurrent detach flushing into `PublishedFramebuffer` cannot be overwritten
            // back to `ready = false` after `present_rgba` returns `true`.
            let full = if self
                .framebuffer
                .read()
                .expect("framebuffer lock")
                .matches_direct_frame(w, h)
            {
                None
            } else {
                self.framebuffer
                    .write()
                    .expect("framebuffer lock")
                    .note_direct_frame(w, h)
            };
            if sink.present_rgba(self.session_id, w, h, decoded.data(), dirty) {
                return (full, true);
            }
            // Sink rejected/failed; fall back to publishing a complete frame.
            let full = self
                .framebuffer
                .write()
                .expect("framebuffer lock")
                .publish_from(decoded, dirty);
            return (full, false);
        }

        let full = self
            .framebuffer
            .write()
            .expect("framebuffer lock")
            .publish_from(decoded, dirty);
        let presented = sink.is_some_and(|sink| {
            sink.present_rgba(
                self.session_id,
                decoded.width(),
                decoded.height(),
                decoded.data(),
                dirty,
            )
        });
        (full, presented)
    }
}

impl Drop for ActiveFramebuffer {
    fn drop(&mut self) {
        let sink = {
            let mut presentation = PRESENTATION.lock().unwrap();
            if presentation.session_id == Some(self.session_id) {
                presentation.latest = Weak::new();
                presentation.session_id = None;
                presentation.sink.clone()
            } else {
                None
            }
        };
        if let Some(sink) = sink {
            sink.clear_latest_frame();
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::AtomicUsize;

    use super::*;

    static TEST_LOCK: Mutex<()> = Mutex::new(());

    struct ResetSink;
    impl Drop for ResetSink {
        fn drop(&mut self) {
            set_global_frame_present_sink(None);
        }
    }

    type PresentCall = (u64, u16, u16, Vec<DirtyRect>);

    struct RecordingSink {
        retains: bool,
        calls: Mutex<Vec<PresentCall>>,
        cleared: AtomicUsize,
    }

    impl RecordingSink {
        fn new(retains: bool) -> Arc<Self> {
            Arc::new(Self {
                retains,
                calls: Mutex::new(Vec::new()),
                cleared: AtomicUsize::new(0),
            })
        }
    }

    impl FramePresentSink for RecordingSink {
        fn present_rgba(
            &self,
            session_id: u64,
            width: u16,
            height: u16,
            _rgba: &[u8],
            dirty: &[DirtyRect],
        ) -> bool {
            self.calls
                .lock()
                .unwrap()
                .push((session_id, width, height, dirty.to_vec()));
            true
        }

        fn retains_latest_frame(&self) -> bool {
            self.retains
        }

        fn clear_latest_frame(&self) {
            self.cleared.fetch_add(1, Ordering::Relaxed);
        }
    }

    #[test]
    fn eager_session_id_registered_before_first_publish() {
        let _serial = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let _reset = ResetSink;

        let active = ActiveFramebuffer::new(Arc::new(RwLock::new(PublishedFramebuffer::new(8, 8))));
        assert_eq!(active_session_id(), Some(active.session_id()));

        drop(active);
        assert_eq!(active_session_id(), None);
    }

    #[test]
    fn publish_forwards_session_id_and_dirty_rects_to_sink() {
        let _serial = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let _reset = ResetSink;

        let dirty = [
            DirtyRect {
                x: 2,
                y: 3,
                w: 4,
                h: 5,
            },
            DirtyRect {
                x: 10,
                y: 6,
                w: 3,
                h: 2,
            },
        ];

        for retains in [true, false] {
            let sink = RecordingSink::new(retains);
            set_global_frame_present_sink(Some(sink.clone()));

            let active =
                ActiveFramebuffer::new(Arc::new(RwLock::new(PublishedFramebuffer::new(16, 12))));
            let decoded = Framebuffer::new(16, 12);
            let (_, presented) = active.publish(&decoded, &dirty);
            assert!(presented);

            let calls = sink.calls.lock().unwrap().clone();
            assert_eq!(calls, vec![(active.session_id(), 16, 12, dirty.to_vec())]);
        }
    }

    #[test]
    fn dropping_old_session_does_not_clobber_newer_session() {
        let _serial = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let _reset = ResetSink;

        let sink = RecordingSink::new(true);
        set_global_frame_present_sink(Some(sink.clone()));

        let first = ActiveFramebuffer::new(Arc::new(RwLock::new(PublishedFramebuffer::new(8, 8))));
        assert_eq!(active_session_id(), Some(first.session_id()));

        let second = ActiveFramebuffer::new(Arc::new(RwLock::new(PublishedFramebuffer::new(8, 8))));
        assert!(second.session_id() > first.session_id());
        assert_eq!(active_session_id(), Some(second.session_id()));

        drop(first);
        assert_eq!(active_session_id(), Some(second.session_id()));
        assert_eq!(sink.cleared.load(Ordering::Relaxed), 0);

        drop(second);
        assert_eq!(active_session_id(), None);
        assert_eq!(sink.cleared.load(Ordering::Relaxed), 1);
    }
}
