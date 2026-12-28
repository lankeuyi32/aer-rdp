use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, Weak};

use crate::audio::AudioJitterBuffer;

struct ActiveAudioSlot {
    session_id: u64,
    buffer: Weak<Mutex<AudioJitterBuffer>>,
}

static NEXT_AUDIO_SESSION_ID: AtomicU64 = AtomicU64::new(1);
static ACTIVE_AUDIO: Mutex<Option<ActiveAudioSlot>> = Mutex::new(None);

/// Session-scoped guard registering the active [`AudioJitterBuffer`] for direct audio output.
pub struct ActiveAudioBuffer {
    session_id: u64,
}

impl ActiveAudioBuffer {
    pub fn register(buffer: Arc<Mutex<AudioJitterBuffer>>) -> Self {
        let session_id = NEXT_AUDIO_SESSION_ID.fetch_add(1, Ordering::Relaxed);
        let mut slot = ACTIVE_AUDIO.lock().unwrap_or_else(|e| e.into_inner());
        *slot = Some(ActiveAudioSlot {
            session_id,
            buffer: Arc::downgrade(&buffer),
        });
        Self { session_id }
    }

    pub fn session_id(&self) -> u64 {
        self.session_id
    }
}

impl Drop for ActiveAudioBuffer {
    fn drop(&mut self) {
        let mut slot = ACTIVE_AUDIO.lock().unwrap_or_else(|e| e.into_inner());
        if slot
            .as_ref()
            .is_some_and(|active| active.session_id == self.session_id)
        {
            *slot = None;
        }
    }
}

/// Returns the active session identifier and its audio jitter buffer, if one is live.
pub fn active_audio_buffer() -> Option<(u64, Arc<Mutex<AudioJitterBuffer>>)> {
    let slot = ACTIVE_AUDIO.lock().unwrap_or_else(|e| e.into_inner());
    let active = slot.as_ref()?;
    let buffer = active.buffer.upgrade()?;
    Some((active.session_id, buffer))
}

#[cfg(test)]
mod tests {
    use tokio::sync::Notify;

    use super::*;

    static TEST_LOCK: Mutex<()> = Mutex::new(());

    fn make_buffer() -> Arc<Mutex<AudioJitterBuffer>> {
        Arc::new(Mutex::new(AudioJitterBuffer::new(Arc::new(Notify::new()))))
    }

    #[test]
    fn register_and_lookup_clears_on_drop() {
        let _serial = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        assert!(active_audio_buffer().is_none());

        let buf = make_buffer();
        let guard = ActiveAudioBuffer::register(Arc::clone(&buf));
        let found = active_audio_buffer().expect("registered buffer should be visible");
        assert_eq!(found.0, guard.session_id());
        assert!(Arc::ptr_eq(&found.1, &buf));

        drop(guard);
        assert!(active_audio_buffer().is_none());
    }

    #[test]
    fn newer_session_replaces_older_and_old_drop_does_not_clear_newer() {
        let _serial = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        assert!(active_audio_buffer().is_none());

        let first_buf = make_buffer();
        let first_guard = ActiveAudioBuffer::register(Arc::clone(&first_buf));

        let second_buf = make_buffer();
        let second_guard = ActiveAudioBuffer::register(Arc::clone(&second_buf));
        assert!(second_guard.session_id() > first_guard.session_id());

        let active = active_audio_buffer().expect("newer session should be active");
        assert_eq!(active.0, second_guard.session_id());
        assert!(Arc::ptr_eq(&active.1, &second_buf));

        // Dropping the superseded session guard must NOT clear the newer session.
        drop(first_guard);
        let still_active = active_audio_buffer().expect("newer session must remain active");
        assert_eq!(still_active.0, second_guard.session_id());
        assert!(Arc::ptr_eq(&still_active.1, &second_buf));

        drop(second_guard);
        assert!(active_audio_buffer().is_none());
    }

    #[test]
    fn lookup_returns_none_if_backing_arc_dropped() {
        let _serial = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let buf = make_buffer();
        let guard = ActiveAudioBuffer::register(buf);
        assert!(active_audio_buffer().is_none());
        drop(guard);
        assert!(active_audio_buffer().is_none());
    }
}
