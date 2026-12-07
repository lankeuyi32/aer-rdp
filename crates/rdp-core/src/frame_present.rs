use std::sync::{Arc, Mutex, RwLock, Weak};

use crate::framebuffer::{DirtyRect, Framebuffer, PublishedFramebuffer};

/// Presents a complete, tightly packed RGBA8888 frame.
pub trait FramePresentSink: Send + Sync {
    /// Returns whether the frame was presented directly.
    fn present_rgba(&self, width: u16, height: u16, rgba: &[u8]) -> bool;
}

struct Presentation {
    sink: Option<Arc<dyn FramePresentSink>>,
    latest: Weak<RwLock<PublishedFramebuffer>>,
}

static PRESENTATION: Mutex<Presentation> = Mutex::new(Presentation {
    sink: None,
    latest: Weak::new(),
});

pub fn set_global_frame_present_sink(sink: Option<Arc<dyn FramePresentSink>>) {
    let previous = std::mem::replace(&mut PRESENTATION.lock().unwrap().sink, sink);
    drop(previous);
}

pub fn get_global_frame_present_sink() -> Option<Arc<dyn FramePresentSink>> {
    PRESENTATION.lock().unwrap().sink.clone()
}

/// Copies the latest published frame from the active session for a newly attached surface.
pub fn latest_published_frame() -> Option<(u16, u16, Vec<u8>)> {
    let framebuffer = PRESENTATION.lock().unwrap().latest.upgrade()?;
    let framebuffer = framebuffer.read().ok()?;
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
        let full = self
            .0
            .write()
            .expect("framebuffer lock")
            .publish_from(decoded, dirty);

        let sink = {
            let mut presentation = PRESENTATION.lock().unwrap();
            presentation.latest = Arc::downgrade(&self.0);
            presentation.sink.clone()
        };
        let presented = sink.is_some_and(|sink| {
            sink.present_rgba(decoded.width(), decoded.height(), decoded.data())
        });
        (full, presented)
    }
}

impl Drop for ActiveFramebuffer {
    fn drop(&mut self) {
        let mut presentation = PRESENTATION.lock().unwrap();
        if std::ptr::eq(presentation.latest.as_ptr(), Arc::as_ptr(&self.0)) {
            presentation.latest = Weak::new();
        }
    }
}
