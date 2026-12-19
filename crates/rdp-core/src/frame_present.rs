use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock, Weak};

use crate::framebuffer::{DirtyRect, Framebuffer, PublishedFramebuffer};

/// Presents a complete, tightly packed RGBA8888 frame.
pub trait FramePresentSink: Send + Sync {
    /// Returns whether the frame was presented directly (or accepted for async presentation).
    ///
    /// `dirty` lists the regions changed since the previous frame passed to this sink. A sink
    /// that keeps its own copy may update only those, but must take the whole frame when it has
    /// no copy of the previous one or the size changed.
    fn present_rgba(&self, width: u16, height: u16, rgba: &[u8], dirty: &[DirtyRect]) -> bool;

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
pub(crate) struct ActiveFramebuffer(pub(crate) Arc<RwLock<PublishedFramebuffer>>);

impl ActiveFramebuffer {
    pub(crate) fn publish(
        &self,
        decoded: &Framebuffer,
        dirty: &[DirtyRect],
    ) -> (Option<DirtyRect>, bool) {
        let sink = {
            let mut presentation = PRESENTATION.lock().unwrap();
            let same_session = std::ptr::eq(presentation.latest.as_ptr(), Arc::as_ptr(&self.0));
            if !same_session || presentation.session_id.is_none() {
                presentation.latest = Arc::downgrade(&self.0);
                presentation.session_id = Some(NEXT_SESSION_ID.fetch_add(1, Ordering::Relaxed));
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
                .0
                .read()
                .expect("framebuffer lock")
                .matches_direct_frame(w, h)
            {
                None
            } else {
                self.0
                    .write()
                    .expect("framebuffer lock")
                    .note_direct_frame(w, h)
            };
            if sink.present_rgba(w, h, decoded.data(), dirty) {
                return (full, true);
            }
            // Sink rejected/failed; fall back to publishing a complete frame.
            let full = self
                .0
                .write()
                .expect("framebuffer lock")
                .publish_from(decoded, dirty);
            return (full, false);
        }

        let full = self
            .0
            .write()
            .expect("framebuffer lock")
            .publish_from(decoded, dirty);
        let presented = sink.is_some_and(|sink| {
            sink.present_rgba(decoded.width(), decoded.height(), decoded.data(), dirty)
        });
        (full, presented)
    }
}

impl Drop for ActiveFramebuffer {
    fn drop(&mut self) {
        let sink = {
            let mut presentation = PRESENTATION.lock().unwrap();
            if std::ptr::eq(presentation.latest.as_ptr(), Arc::as_ptr(&self.0)) {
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
