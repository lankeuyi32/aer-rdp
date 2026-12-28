use std::ffi::{CStr, c_char, c_int, c_void};
use std::ptr;
use std::sync::{Arc, Condvar, LazyLock, Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

use rdp_core::audio_output::active_audio_buffer;
use rdp_core::stats::{audio_backend, record_audio_backend};
use rdp_core::{AudioJitterBuffer, AudioStreamFormat};
use tracing::{info, warn};

const ANDROID_LOG_INFO: c_int = 4;
const ANDROID_LOG_WARN: c_int = 5;

#[link(name = "log")]
unsafe extern "C" {
    fn __android_log_print(prio: c_int, tag: *const c_char, fmt: *const c_char, ...) -> c_int;
}

fn log_info(msg: &str) {
    info!("{msg}");
    let len = msg.len().min(c_int::MAX as usize) as c_int;
    // SAFETY: Tag and format are static NUL-terminated C strings; `%.*s` reads at most `len` bytes.
    unsafe {
        let _ = __android_log_print(
            ANDROID_LOG_INFO,
            c"AerRdpAudio".as_ptr(),
            c"%.*s".as_ptr(),
            len,
            msg.as_ptr().cast::<c_char>(),
        );
    }
}

fn log_warn(msg: &str) {
    warn!("{msg}");
    let len = msg.len().min(c_int::MAX as usize) as c_int;
    // SAFETY: Tag and format are static NUL-terminated C strings; `%.*s` reads at most `len` bytes.
    unsafe {
        let _ = __android_log_print(
            ANDROID_LOG_WARN,
            c"AerRdpAudio".as_ptr(),
            c"%.*s".as_ptr(),
            len,
            msg.as_ptr().cast::<c_char>(),
        );
    }
}

// Android Bionic `<dlfcn.h>` defines different `RTLD_NOW` values for LP64 vs ILP32.
#[cfg(target_pointer_width = "64")]
const RTLD_NOW: c_int = 0x00002;
#[cfg(target_pointer_width = "32")]
const RTLD_NOW: c_int = 0x00000;

// Android NDK `<aaudio/AAudio.h>` constants (API 26+).
const AAUDIO_OK: i32 = 0;
const AAUDIO_ERROR_DISCONNECTED: i32 = -899;
const AAUDIO_ERROR_TIMEOUT: i32 = -885;
const AAUDIO_ERROR_WOULD_BLOCK: i32 = -884;

const AAUDIO_DIRECTION_OUTPUT: i32 = 0;
const AAUDIO_FORMAT_PCM_I16: i32 = 1;
const AAUDIO_SHARING_MODE_SHARED: i32 = 1;
const AAUDIO_PERFORMANCE_MODE_NONE: i32 = 10;
const AAUDIO_USAGE_MEDIA: i32 = 1;
const AAUDIO_CONTENT_TYPE_MUSIC: i32 = 2;

const BUFFER_CAPACITY_MS: i64 = 250;
const MIN_BUFFER_SIZE_MS: i64 = 80;
const MAX_BUFFER_SIZE_MS: i64 = 120;
const WRITE_CHUNK_MS: u32 = 20;
const WRITE_TIMEOUT_NS: i64 = 40_000_000; // 40ms
const IDLE_SLEEP: Duration = Duration::from_millis(10);
const PAUSED_TICK: Duration = Duration::from_millis(20);
const REOPEN_RETRY_INTERVAL: Duration = Duration::from_millis(200);
const STOP_WAIT_TIMEOUT: Duration = Duration::from_millis(250);

#[link(name = "dl")]
unsafe extern "C" {
    fn dlopen(filename: *const c_char, flags: c_int) -> *mut c_void;
    fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
}

#[repr(C)]
struct AAudioStreamBuilder {
    _private: [u8; 0],
}

#[repr(C)]
struct AAudioStream {
    _private: [u8; 0],
}

struct AAudioApi {
    create_stream_builder: unsafe extern "C" fn(*mut *mut AAudioStreamBuilder) -> i32,
    builder_delete: unsafe extern "C" fn(*mut AAudioStreamBuilder) -> i32,
    builder_set_direction: unsafe extern "C" fn(*mut AAudioStreamBuilder, i32),
    builder_set_format: unsafe extern "C" fn(*mut AAudioStreamBuilder, i32),
    builder_set_sample_rate: unsafe extern "C" fn(*mut AAudioStreamBuilder, i32),
    builder_set_channel_count: unsafe extern "C" fn(*mut AAudioStreamBuilder, i32),
    builder_set_sharing_mode: unsafe extern "C" fn(*mut AAudioStreamBuilder, i32),
    builder_set_performance_mode: unsafe extern "C" fn(*mut AAudioStreamBuilder, i32),
    builder_set_buffer_capacity_in_frames: unsafe extern "C" fn(*mut AAudioStreamBuilder, i32),
    builder_open_stream:
        unsafe extern "C" fn(*mut AAudioStreamBuilder, *mut *mut AAudioStream) -> i32,
    // Optional API 28+ builder setters.
    builder_set_usage: Option<unsafe extern "C" fn(*mut AAudioStreamBuilder, i32)>,
    builder_set_content_type: Option<unsafe extern "C" fn(*mut AAudioStreamBuilder, i32)>,
    stream_close: unsafe extern "C" fn(*mut AAudioStream) -> i32,
    stream_request_start: unsafe extern "C" fn(*mut AAudioStream) -> i32,
    stream_request_pause: unsafe extern "C" fn(*mut AAudioStream) -> i32,
    stream_request_flush: unsafe extern "C" fn(*mut AAudioStream) -> i32,
    stream_request_stop: unsafe extern "C" fn(*mut AAudioStream) -> i32,
    stream_write: unsafe extern "C" fn(*mut AAudioStream, *const c_void, i32, i64) -> i32,
    stream_get_frames_read: unsafe extern "C" fn(*mut AAudioStream) -> i64,
    stream_get_frames_per_burst: unsafe extern "C" fn(*mut AAudioStream) -> i32,
    stream_get_buffer_capacity_in_frames: unsafe extern "C" fn(*mut AAudioStream) -> i32,
    stream_set_buffer_size_in_frames: unsafe extern "C" fn(*mut AAudioStream, i32) -> i32,
}

fn load_aaudio_api() -> Option<&'static AAudioApi> {
    static API: OnceLock<Option<AAudioApi>> = OnceLock::new();
    API.get_or_init(|| {
        // SAFETY: `c"libaaudio.so"` is a static NUL-terminated string. The dlopen handle is
        // intentionally retained for process lifetime because the function pointers are `'static`.
        let handle = unsafe { dlopen(c"libaaudio.so".as_ptr(), RTLD_NOW) };
        if handle.is_null() {
            log_info("dlopen(libaaudio.so) unavailable on this device; falling back to AudioTrack");
            return None;
        }

        macro_rules! load_req {
            ($sym:expr, $ty:ty) => {{
                let sym: &CStr = $sym;
                // SAFETY: `handle` is valid and `sym` is NUL-terminated.
                let ptr = unsafe { dlsym(handle, sym.as_ptr()) };
                if ptr.is_null() {
                    log_warn(&format!("missing required symbol in libaaudio.so: {sym:?}"));
                    return None;
                }
                // SAFETY: `ptr` is non-null and matches the Android NDK AAudio C ABI `$ty`.
                unsafe { std::mem::transmute::<*mut c_void, $ty>(ptr) }
            }};
        }

        macro_rules! load_opt {
            ($sym:expr, $ty:ty) => {{
                let sym: &CStr = $sym;
                // SAFETY: `handle` is valid and `sym` is NUL-terminated.
                let ptr = unsafe { dlsym(handle, sym.as_ptr()) };
                if ptr.is_null() {
                    None
                } else {
                    // SAFETY: `ptr` is non-null and matches the Android NDK AAudio C ABI `$ty`.
                    Some(unsafe { std::mem::transmute::<*mut c_void, $ty>(ptr) })
                }
            }};
        }

        Some(AAudioApi {
            create_stream_builder: load_req!(
                c"AAudio_createStreamBuilder",
                unsafe extern "C" fn(*mut *mut AAudioStreamBuilder) -> i32
            ),
            builder_delete: load_req!(
                c"AAudioStreamBuilder_delete",
                unsafe extern "C" fn(*mut AAudioStreamBuilder) -> i32
            ),
            builder_set_direction: load_req!(
                c"AAudioStreamBuilder_setDirection",
                unsafe extern "C" fn(*mut AAudioStreamBuilder, i32)
            ),
            builder_set_format: load_req!(
                c"AAudioStreamBuilder_setFormat",
                unsafe extern "C" fn(*mut AAudioStreamBuilder, i32)
            ),
            builder_set_sample_rate: load_req!(
                c"AAudioStreamBuilder_setSampleRate",
                unsafe extern "C" fn(*mut AAudioStreamBuilder, i32)
            ),
            builder_set_channel_count: load_req!(
                c"AAudioStreamBuilder_setChannelCount",
                unsafe extern "C" fn(*mut AAudioStreamBuilder, i32)
            ),
            builder_set_sharing_mode: load_req!(
                c"AAudioStreamBuilder_setSharingMode",
                unsafe extern "C" fn(*mut AAudioStreamBuilder, i32)
            ),
            builder_set_performance_mode: load_req!(
                c"AAudioStreamBuilder_setPerformanceMode",
                unsafe extern "C" fn(*mut AAudioStreamBuilder, i32)
            ),
            builder_set_buffer_capacity_in_frames: load_req!(
                c"AAudioStreamBuilder_setBufferCapacityInFrames",
                unsafe extern "C" fn(*mut AAudioStreamBuilder, i32)
            ),
            builder_open_stream: load_req!(
                c"AAudioStreamBuilder_openStream",
                unsafe extern "C" fn(*mut AAudioStreamBuilder, *mut *mut AAudioStream) -> i32
            ),
            builder_set_usage: load_opt!(
                c"AAudioStreamBuilder_setUsage",
                unsafe extern "C" fn(*mut AAudioStreamBuilder, i32)
            ),
            builder_set_content_type: load_opt!(
                c"AAudioStreamBuilder_setContentType",
                unsafe extern "C" fn(*mut AAudioStreamBuilder, i32)
            ),
            stream_close: load_req!(
                c"AAudioStream_close",
                unsafe extern "C" fn(*mut AAudioStream) -> i32
            ),
            stream_request_start: load_req!(
                c"AAudioStream_requestStart",
                unsafe extern "C" fn(*mut AAudioStream) -> i32
            ),
            stream_request_pause: load_req!(
                c"AAudioStream_requestPause",
                unsafe extern "C" fn(*mut AAudioStream) -> i32
            ),
            stream_request_flush: load_req!(
                c"AAudioStream_requestFlush",
                unsafe extern "C" fn(*mut AAudioStream) -> i32
            ),
            stream_request_stop: load_req!(
                c"AAudioStream_requestStop",
                unsafe extern "C" fn(*mut AAudioStream) -> i32
            ),
            stream_write: load_req!(
                c"AAudioStream_write",
                unsafe extern "C" fn(*mut AAudioStream, *const c_void, i32, i64) -> i32
            ),
            stream_get_frames_read: load_req!(
                c"AAudioStream_getFramesRead",
                unsafe extern "C" fn(*mut AAudioStream) -> i64
            ),
            stream_get_frames_per_burst: load_req!(
                c"AAudioStream_getFramesPerBurst",
                unsafe extern "C" fn(*mut AAudioStream) -> i32
            ),
            stream_get_buffer_capacity_in_frames: load_req!(
                c"AAudioStream_getBufferCapacityInFrames",
                unsafe extern "C" fn(*mut AAudioStream) -> i32
            ),
            stream_set_buffer_size_in_frames: load_req!(
                c"AAudioStream_setBufferSizeInFrames",
                unsafe extern "C" fn(*mut AAudioStream, i32) -> i32
            ),
        })
    })
    .as_ref()
}

fn compute_target_buffer_frames(sample_rate: i32, frames_per_burst: i32, capacity: i32) -> i32 {
    let min_frames = ((i64::from(sample_rate) * MIN_BUFFER_SIZE_MS) / 1000).max(1) as i32;
    let max_frames = ((i64::from(sample_rate) * MAX_BUFFER_SIZE_MS) / 1000).max(i64::from(min_frames)) as i32;
    let burst = frames_per_burst.max(1);
    let burst_target = if frames_per_burst > 0 {
        burst.saturating_mul(4)
    } else {
        min_frames
    };
    let desired = burst_target.clamp(min_frames, max_frames);
    if capacity > 0 {
        let floor = burst.min(capacity);
        desired.min(capacity).max(floor)
    } else {
        desired
    }
}

struct OpenedStream {
    api: &'static AAudioApi,
    raw: *mut AAudioStream,
}

// Exclusive ownership of the AAudio stream transfers from `start()` to the single worker thread.
unsafe impl Send for OpenedStream {}

impl OpenedStream {
    fn open_and_start(api: &'static AAudioApi, sample_rate: i32, channels: i32) -> Option<Self> {
        if sample_rate <= 0 || !(1..=2).contains(&channels) {
            return None;
        }

        let mut builder: *mut AAudioStreamBuilder = ptr::null_mut();
        // SAFETY: `builder` is a valid out-pointer.
        let create_res = unsafe { (api.create_stream_builder)(&mut builder) };
        if create_res != AAUDIO_OK || builder.is_null() {
            log_warn(&format!("AAudio_createStreamBuilder failed: error={create_res}"));
            return None;
        }

        let capacity_frames =
            ((i64::from(sample_rate) * BUFFER_CAPACITY_MS) / 1000).clamp(1, i64::from(i32::MAX))
                as i32;

        // SAFETY: `builder` is a live AAudioStreamBuilder owned by this function.
        unsafe {
            (api.builder_set_direction)(builder, AAUDIO_DIRECTION_OUTPUT);
            (api.builder_set_format)(builder, AAUDIO_FORMAT_PCM_I16);
            (api.builder_set_sample_rate)(builder, sample_rate);
            (api.builder_set_channel_count)(builder, channels);
            (api.builder_set_sharing_mode)(builder, AAUDIO_SHARING_MODE_SHARED);
            (api.builder_set_performance_mode)(builder, AAUDIO_PERFORMANCE_MODE_NONE);
            (api.builder_set_buffer_capacity_in_frames)(builder, capacity_frames);
            if let Some(set_usage) = api.builder_set_usage {
                set_usage(builder, AAUDIO_USAGE_MEDIA);
            }
            if let Some(set_content_type) = api.builder_set_content_type {
                set_content_type(builder, AAUDIO_CONTENT_TYPE_MUSIC);
            }
        }

        let mut stream_ptr: *mut AAudioStream = ptr::null_mut();
        // SAFETY: `builder` is valid and `stream_ptr` is a valid out-pointer.
        let open_res = unsafe { (api.builder_open_stream)(builder, &mut stream_ptr) };
        // SAFETY: `builder` is always deleted immediately after `openStream`.
        unsafe {
            let _ = (api.builder_delete)(builder);
        }

        if open_res != AAUDIO_OK || stream_ptr.is_null() {
            log_warn(&format!(
                "AAudioStreamBuilder_openStream failed: error={open_res} rate={sample_rate} ch={channels}"
            ));
            return None;
        }

        let opened = Self {
            api,
            raw: stream_ptr,
        };

        // SAFETY: `opened.raw` is a live opened AAudio stream.
        let frames_per_burst = unsafe { (api.stream_get_frames_per_burst)(opened.raw) };
        // SAFETY: `opened.raw` is a live opened AAudio stream.
        let capacity = unsafe { (api.stream_get_buffer_capacity_in_frames)(opened.raw) };
        let target_buf = compute_target_buffer_frames(sample_rate, frames_per_burst, capacity);
        // SAFETY: `opened.raw` is a live opened AAudio stream.
        let actual_buf = unsafe { (api.stream_set_buffer_size_in_frames)(opened.raw, target_buf) };

        let start_res = opened.request_start();
        if start_res != AAUDIO_OK {
            log_warn(&format!(
                "AAudioStream_requestStart failed: error={start_res} rate={sample_rate} ch={channels}"
            ));
            return None;
        }

        log_info(&format!(
            "Native Android AAudio stream opened and started: rate={sample_rate} ch={channels} burst={frames_per_burst} cap={capacity} target_buf={target_buf} actual_buf={actual_buf}"
        ));
        Some(opened)
    }

    fn request_start(&self) -> i32 {
        // SAFETY: `self.raw` is exclusively owned by this `OpenedStream`.
        unsafe { (self.api.stream_request_start)(self.raw) }
    }

    fn pause_and_flush(&self) {
        // SAFETY: `self.raw` is exclusively owned by this `OpenedStream`.
        // AAudio requires pausing before flushing.
        unsafe {
            let _ = (self.api.stream_request_pause)(self.raw);
            let _ = (self.api.stream_request_flush)(self.raw);
        }
    }

    fn frames_read(&self) -> i64 {
        // SAFETY: `self.raw` is exclusively owned by this `OpenedStream`.
        unsafe { (self.api.stream_get_frames_read)(self.raw) }
    }

    fn write(&self, data: &[u8], num_frames: i32, timeout_ns: i64) -> i32 {
        // SAFETY: `self.raw` is valid and `data` contains at least `num_frames` PCM frames.
        unsafe {
            (self.api.stream_write)(self.raw, data.as_ptr().cast::<c_void>(), num_frames, timeout_ns)
        }
    }
}

impl Drop for OpenedStream {
    fn drop(&mut self) {
        log_info("Closing native Android AAudio stream");
        // SAFETY: `self.raw` is exclusively owned and closed exactly once on drop.
        unsafe {
            let _ = (self.api.stream_request_stop)(self.raw);
            let _ = (self.api.stream_close)(self.raw);
        }
    }
}

struct AudioControlState {
    running: bool,
    paused: bool,
    generation: u64,
    duck_gain: f32,
    session_id: u64,
    format: AudioStreamFormat,
    jitter_buffer: Option<Arc<Mutex<AudioJitterBuffer>>>,
    pending_stream: Option<OpenedStream>,
    worker_alive: bool,
    worker_idle: bool,
}

impl Default for AudioControlState {
    fn default() -> Self {
        Self {
            running: false,
            paused: false,
            generation: 0,
            duck_gain: 1.0,
            session_id: 0,
            format: AudioStreamFormat::default(),
            jitter_buffer: None,
            pending_stream: None,
            worker_alive: false,
            worker_idle: true,
        }
    }
}

struct AndroidAudioEngine {
    state: Mutex<AudioControlState>,
    condvar: Condvar,
}

impl AndroidAudioEngine {
    fn new() -> Arc<Self> {
        let engine = Arc::new(Self {
            state: Mutex::new(AudioControlState::default()),
            condvar: Condvar::new(),
        });
        let worker = Arc::clone(&engine);
        if thread::Builder::new()
            .name("aer-rdp-audio".to_owned())
            .spawn(move || worker.worker_loop())
            .is_ok()
        {
            let mut state = engine.state.lock().unwrap_or_else(|e| e.into_inner());
            state.worker_alive = true;
        }
        engine
    }

    fn start(&self, sample_rate: i32, channels: i32, bits_per_sample: i32) -> bool {
        if sample_rate <= 0 || !(1..=2).contains(&channels) || bits_per_sample != 16 {
            return false;
        }
        let Some(api) = load_aaudio_api() else {
            record_audio_backend(audio_backend::PLATFORM_FALLBACK);
            return false;
        };
        let Some((session_id, jitter_buffer)) = active_audio_buffer() else {
            return false;
        };

        {
            let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            if !state.worker_alive {
                record_audio_backend(audio_backend::PLATFORM_FALLBACK);
                return false;
            }
        }

        // Stop any prior stream cleanly before opening the new AAudio stream so we never
        // hold two hardware streams simultaneously.
        self.stop();

        let Some(opened) = OpenedStream::open_and_start(api, sample_rate, channels) else {
            record_audio_backend(audio_backend::PLATFORM_FALLBACK);
            return false;
        };
        record_audio_backend(audio_backend::DIRECT_NATIVE);

        let format = AudioStreamFormat {
            sample_rate: sample_rate as u32,
            channels: channels as u16,
            bits_per_sample: 16,
        };

        let dropped_pending = {
            let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            state.generation = state.generation.wrapping_add(1);
            state.running = true;
            state.paused = false;
            state.duck_gain = 1.0;
            state.session_id = session_id;
            state.format = format;
            state.jitter_buffer = Some(jitter_buffer);
            let old = state.pending_stream.replace(opened);
            self.condvar.notify_all();
            old
        };
        drop(dropped_pending);
        true
    }

    fn pause(&self) {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.paused = true;
        self.condvar.notify_all();
    }

    fn resume(&self) {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.paused = false;
        self.condvar.notify_all();
    }

    fn set_duck_gain(&self, gain: f32) {
        let clamped = if gain.is_nan() {
            1.0
        } else {
            gain.clamp(0.0, 1.0)
        };
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.duck_gain = clamped;
        self.condvar.notify_all();
    }

    fn stop(&self) {
        let (dropped_pending, prev_jb) = {
            let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            state.generation = state.generation.wrapping_add(1);
            state.running = false;
            state.paused = false;
            state.duck_gain = 1.0;
            state.session_id = 0;
            let prev_jb = state.jitter_buffer.take();
            let pending = state.pending_stream.take();
            self.condvar.notify_all();
            let _ = self
                .condvar
                .wait_timeout_while(state, STOP_WAIT_TIMEOUT, |s| !s.worker_idle);
            (pending, prev_jb)
        };
        if let Some(jb) = prev_jb {
            let mut guard = jb.lock().unwrap_or_else(|e| e.into_inner());
            guard.set_duck_gain(1.0);
        }
        drop(dropped_pending);
    }

    fn wait_interruptible(&self, generation: u64, expected_paused: bool, dur: Duration) {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let _ = self.condvar.wait_timeout_while(state, dur, |s| {
            s.running && s.generation == generation && s.paused == expected_paused
        });
    }

    fn is_generation_interrupted(&self, generation: u64) -> bool {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        !state.running || state.paused || state.generation != generation
    }

    fn worker_loop(self: Arc<Self>) {
        let mut stream: Option<OpenedStream> = None;
        let mut active_jb: Option<Arc<Mutex<AudioJitterBuffer>>> = None;
        let mut stream_paused = false;
        let mut active_generation: u64 = 0;
        let mut active_format = AudioStreamFormat::default();
        let mut last_frames_read: i64 = 0;
        let mut frames_written_to_stream: i64 = 0;
        let mut last_virtual_tick = Instant::now();
        let mut virtual_frame_rem: f64 = 0.0;
        let mut last_reopen_attempt: Option<Instant> = None;
        let mut pcm_buf: Vec<u8> = Vec::with_capacity(48_000 / 50 * 4);

        loop {
            let (generation, session_id, paused, duck_gain, jb, pending, configured_format) = {
                let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
                if !state.running {
                    // Drop any live AAudio stream outside the mutex before going idle.
                    if stream.is_some() {
                        drop(state);
                        drop_stream_and_credit(
                            &mut stream,
                            active_jb.as_ref(),
                            &mut frames_written_to_stream,
                            &mut last_frames_read,
                            0,
                        );
                        active_jb = None;
                        stream_paused = false;
                        continue;
                    }
                    active_jb = None;
                    state.worker_idle = true;
                    self.condvar.notify_all();
                    while !state.running {
                        state = self.condvar.wait(state).unwrap_or_else(|e| e.into_inner());
                    }
                }
                state.worker_idle = false;
                (
                    state.generation,
                    state.session_id,
                    state.paused,
                    state.duck_gain,
                    state.jitter_buffer.clone(),
                    state.pending_stream.take(),
                    state.format,
                )
            };

            if generation != active_generation {
                drop_stream_and_credit(
                    &mut stream,
                    active_jb.as_ref(),
                    &mut frames_written_to_stream,
                    &mut last_frames_read,
                    0,
                );
                active_generation = generation;
                active_format = configured_format;
                stream = pending;
                stream_paused = false;
                last_frames_read = stream.as_ref().map_or(0, OpenedStream::frames_read).max(0);
                frames_written_to_stream = last_frames_read;
                last_virtual_tick = Instant::now();
                virtual_frame_rem = 0.0;
                last_reopen_attempt = None;
                log_info(&format!(
                    "Native Android AAudio worker attached: session={session_id} rate={} ch={}",
                    active_format.sample_rate, active_format.channels
                ));
                if stream.is_some() {
                    record_audio_backend(audio_backend::DIRECT_NATIVE);
                }
            } else if let Some(unexpected_pending) = pending {
                drop(unexpected_pending);
            }

            let Some(jb) = jb else {
                drop_stream_and_credit(
                    &mut stream,
                    active_jb.as_ref(),
                    &mut frames_written_to_stream,
                    &mut last_frames_read,
                    0,
                );
                active_jb = None;
                self.wait_interruptible(active_generation, paused, PAUSED_TICK);
                continue;
            };
            active_jb = Some(Arc::clone(&jb));

            if paused {
                if let Some(ref s) = stream
                    && !stream_paused
                {
                    let discarded = compute_uncredited_stream_frames(
                        frames_written_to_stream,
                        last_frames_read,
                        s.frames_read(),
                        0,
                    );
                    credit_discarded_frames(&jb, discarded);
                    s.pause_and_flush();
                    stream_paused = true;
                    last_frames_read = s.frames_read().max(0);
                    frames_written_to_stream = last_frames_read;
                    last_virtual_tick = Instant::now();
                    virtual_frame_rem = 0.0;
                }
                self.wait_interruptible(active_generation, true, PAUSED_TICK);
                drain_virtual_clock(&jb, &mut last_virtual_tick, &mut virtual_frame_rem);
                continue;
            }

            if stream_paused {
                if let Some(ref s) = stream {
                    let start_res = s.request_start();
                    if start_res == AAUDIO_OK {
                        stream_paused = false;
                        last_frames_read = s.frames_read().max(0);
                        frames_written_to_stream = last_frames_read;
                    } else {
                        log_warn(&format!(
                            "AAudioStream_requestStart on resume failed: error={start_res}; reopening"
                        ));
                        drop_stream_and_credit(
                            &mut stream,
                            Some(&jb),
                            &mut frames_written_to_stream,
                            &mut last_frames_read,
                            0,
                        );
                        stream_paused = false;
                        last_reopen_attempt = None;
                    }
                } else {
                    stream_paused = false;
                }
            }

            // Reopen if disconnected or if format changed.
            if stream.is_none() {
                let should_try_reopen =
                    last_reopen_attempt.is_none_or(|t| t.elapsed() >= REOPEN_RETRY_INTERVAL);
                if should_try_reopen {
                    last_reopen_attempt = Some(Instant::now());
                    let target_fmt = {
                        let guard = jb.lock().unwrap_or_else(|e| e.into_inner());
                        guard.format()
                    };
                    if target_fmt.sample_rate > 0
                        && (1..=2).contains(&target_fmt.channels)
                        && target_fmt.bits_per_sample == 16
                        && let Some(api) = load_aaudio_api()
                        && let Some(reopened) = OpenedStream::open_and_start(
                            api,
                            target_fmt.sample_rate as i32,
                            i32::from(target_fmt.channels),
                        )
                    {
                        active_format = target_fmt;
                        last_frames_read = reopened.frames_read().max(0);
                        frames_written_to_stream = last_frames_read;
                        stream = Some(reopened);
                        stream_paused = false;
                        last_reopen_attempt = None;
                        last_virtual_tick = Instant::now();
                        virtual_frame_rem = 0.0;
                    }
                }
                if stream.is_none() {
                    self.wait_interruptible(active_generation, false, PAUSED_TICK);
                    drain_virtual_clock(&jb, &mut last_virtual_tick, &mut virtual_frame_rem);
                    continue;
                }
            }

            let Some(ref active_stream) = stream else {
                continue;
            };
            record_audio_backend(audio_backend::DIRECT_NATIVE);

            let frames_read_now = active_stream.frames_read().max(0);
            let played_delta = frames_read_now.saturating_sub(last_frames_read).max(0) as usize;

            let frame_bytes = active_format.frame_bytes().max(1);
            let chunk_frames = active_format.ms_to_frames(WRITE_CHUNK_MS).max(1);
            let chunk_bytes = chunk_frames * frame_bytes;
            if pcm_buf.len() < chunk_bytes {
                pcm_buf.resize(chunk_bytes, 0);
            }

            let (format_changed, frames_pulled) = {
                let mut guard = jb.lock().unwrap_or_else(|e| e.into_inner());
                let current_fmt = guard.format();
                if current_fmt != active_format {
                    (Some(current_fmt), 0)
                } else {
                    guard.set_duck_gain(duck_gain);
                    let queued = guard.queued_frames();
                    let pull_frames = chunk_frames.min(queued);
                    if pull_frames == 0 {
                        let _ = guard.read_pcm_frames(&mut [], played_delta);
                        (None, 0)
                    } else {
                        let stats = guard.read_pcm_frames(
                            &mut pcm_buf[..pull_frames * frame_bytes],
                            played_delta,
                        );
                        (None, stats.frames_read)
                    }
                }
            };

            if let Some(new_fmt) = format_changed {
                log_info(&format!(
                    "Audio format changed mid-session ({}Hz/{}ch -> {}Hz/{}ch); reopening AAudio stream",
                    active_format.sample_rate,
                    active_format.channels,
                    new_fmt.sample_rate,
                    new_fmt.channels
                ));
                drop_stream_and_credit(
                    &mut stream,
                    Some(&jb),
                    &mut frames_written_to_stream,
                    &mut last_frames_read,
                    0,
                );
                stream_paused = false;
                active_format = new_fmt;
                last_reopen_attempt = None;
                last_virtual_tick = Instant::now();
                virtual_frame_rem = 0.0;
                continue;
            }

            last_frames_read = frames_read_now;
            last_virtual_tick = Instant::now();
            virtual_frame_rem = 0.0;

            if frames_pulled == 0 {
                self.wait_interruptible(active_generation, false, IDLE_SLEEP);
                continue;
            }

            let mut offset_frames = 0usize;
            let mut remaining = frames_pulled;
            let mut timeouts = 0u32;
            let mut stream_failed = false;

            while remaining > 0 {
                let byte_offset = offset_frames * frame_bytes;
                let res = active_stream.write(
                    &pcm_buf[byte_offset..],
                    remaining as i32,
                    WRITE_TIMEOUT_NS,
                );
                if res > 0 {
                    let written = (res as usize).min(remaining);
                    frames_written_to_stream =
                        frames_written_to_stream.saturating_add(i64::from(res));
                    offset_frames += written;
                    remaining -= written;
                    timeouts = 0;
                } else if res == 0
                    || res == AAUDIO_ERROR_TIMEOUT
                    || res == AAUDIO_ERROR_WOULD_BLOCK
                {
                    timeouts += 1;
                    if timeouts >= 2 || self.is_generation_interrupted(active_generation) {
                        break;
                    }
                } else {
                    if res == AAUDIO_ERROR_DISCONNECTED {
                        log_warn(&format!(
                            "AAudio stream disconnected (session={session_id}); reopening stream"
                        ));
                    } else {
                        log_warn(&format!(
                            "AAudioStream_write failed (session={session_id}, error={res}); reopening stream"
                        ));
                    }
                    stream_failed = true;
                    break;
                }
            }

            if stream_failed {
                drop_stream_and_credit(
                    &mut stream,
                    Some(&jb),
                    &mut frames_written_to_stream,
                    &mut last_frames_read,
                    remaining,
                );
                stream_paused = false;
                last_reopen_attempt = None;
                last_virtual_tick = Instant::now();
                virtual_frame_rem = 0.0;
            } else if remaining > 0 {
                credit_discarded_frames(&jb, remaining);
            }
        }
    }
}

fn compute_uncredited_stream_frames(
    frames_written_to_stream: i64,
    last_frames_read: i64,
    current_frames_read: i64,
    unwritten_chunk_frames: usize,
) -> usize {
    let read_now = current_frames_read.max(0);
    let played_since_last = read_now.saturating_sub(last_frames_read).max(0) as usize;
    let unplayed_in_stream = frames_written_to_stream
        .saturating_sub(read_now)
        .max(0) as usize;
    played_since_last
        .saturating_add(unplayed_in_stream)
        .saturating_add(unwritten_chunk_frames)
}

fn credit_discarded_frames(jb: &Arc<Mutex<AudioJitterBuffer>>, discarded_frames: usize) {
    if discarded_frames == 0 {
        return;
    }
    let mut guard = jb.lock().unwrap_or_else(|e| e.into_inner());
    let _ = guard.read_pcm_frames(&mut [], discarded_frames);
}

fn drop_stream_and_credit(
    stream: &mut Option<OpenedStream>,
    jb: Option<&Arc<Mutex<AudioJitterBuffer>>>,
    frames_written_to_stream: &mut i64,
    last_frames_read: &mut i64,
    unwritten_chunk_frames: usize,
) {
    if let Some(s) = stream.take() {
        if let Some(jb) = jb {
            let discarded = compute_uncredited_stream_frames(
                *frames_written_to_stream,
                *last_frames_read,
                s.frames_read(),
                unwritten_chunk_frames,
            );
            credit_discarded_frames(jb, discarded);
        }
        drop(s);
    } else if unwritten_chunk_frames > 0
        && let Some(jb) = jb
    {
        credit_discarded_frames(jb, unwritten_chunk_frames);
    }
    *frames_written_to_stream = 0;
    *last_frames_read = 0;
}

fn drain_virtual_clock(
    jb: &Arc<Mutex<AudioJitterBuffer>>,
    last_tick: &mut Instant,
    remainder: &mut f64,
) {
    let now = Instant::now();
    let elapsed = now.saturating_duration_since(*last_tick);
    *last_tick = now;

    let mut guard = jb.lock().unwrap_or_else(|e| e.into_inner());
    let sample_rate = guard.format().sample_rate;
    if sample_rate == 0 {
        return;
    }
    let exact = elapsed.as_secs_f64() * f64::from(sample_rate) + *remainder;
    let virtual_frames = exact.floor().max(0.0) as usize;
    *remainder = (exact - virtual_frames as f64).clamp(0.0, 1.0);
    let _ = guard.read_pcm_frames(&mut [], virtual_frames);
}

static AUDIO_ENGINE: LazyLock<Arc<AndroidAudioEngine>> = LazyLock::new(AndroidAudioEngine::new);

/// Starts direct native AAudio playback from the active session's [`AudioJitterBuffer`].
/// Returns `1` (`true`) on success or `0` (`false`) so the caller can fall back to `AudioTrack`.
#[unsafe(no_mangle)]
pub extern "C" fn Java_dev_aer_rdp_MainActivity_nativeStartAudio(
    _env: *mut c_void,
    _obj: *mut c_void,
    sample_rate: i32,
    channels: i32,
    bits_per_sample: i32,
) -> u8 {
    u8::from(AUDIO_ENGINE.start(sample_rate, channels, bits_per_sample))
}

/// Pauses native AAudio playback while keeping virtual-clock confirm pacing active.
#[unsafe(no_mangle)]
pub extern "C" fn Java_dev_aer_rdp_MainActivity_nativePauseAudio(
    _env: *mut c_void,
    _obj: *mut c_void,
) {
    AUDIO_ENGINE.pause();
}

/// Resumes native AAudio playback.
#[unsafe(no_mangle)]
pub extern "C" fn Java_dev_aer_rdp_MainActivity_nativeResumeAudio(
    _env: *mut c_void,
    _obj: *mut c_void,
) {
    AUDIO_ENGINE.resume();
}

/// Applies transient OS audio-focus ducking gain (`0.0..=1.0`) without altering user volume.
#[unsafe(no_mangle)]
pub extern "C" fn Java_dev_aer_rdp_MainActivity_nativeSetAudioDuckGain(
    _env: *mut c_void,
    _obj: *mut c_void,
    gain: f32,
) {
    AUDIO_ENGINE.set_duck_gain(gain);
}

/// Stops native AAudio playback and closes the hardware stream.
#[unsafe(no_mangle)]
pub extern "C" fn Java_dev_aer_rdp_MainActivity_nativeStopAudio(
    _env: *mut c_void,
    _obj: *mut c_void,
) {
    AUDIO_ENGINE.stop();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn target_buffer_frames_clamps_within_window_and_capacity() {
        // 48kHz: 80ms = 3840, 120ms = 5760, capacity 250ms = 12000
        assert_eq!(compute_target_buffer_frames(48_000, 192, 12_000), 3_840);
        assert_eq!(compute_target_buffer_frames(48_000, 1_200, 12_000), 4_800);
        assert_eq!(compute_target_buffer_frames(48_000, 2_000, 12_000), 5_760);
        // Clamped by smaller device capacity
        assert_eq!(compute_target_buffer_frames(48_000, 1_200, 2_400), 2_400);
    }
}
