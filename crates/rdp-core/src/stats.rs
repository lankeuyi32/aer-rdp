use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

/// Cumulative counters for the active session, read by the performance overlay.
/// Readers compute per-second rates from deltas; `*_MAX` values reset on read.
pub mod stat {
    pub const BYTES_RECEIVED: u32 = 0;
    pub const PDUS: u32 = 1;
    pub const PDU_PROCESS_US_TOTAL: u32 = 2;
    pub const PDU_PROCESS_US_MAX: u32 = 3;
    pub const FRAMES_PUBLISHED: u32 = 4;
    pub const FRAMES_PRESENTED: u32 = 5;
    pub const PRESENT_US_TOTAL: u32 = 6;
    pub const PRESENT_US_MAX: u32 = 7;
    pub const FRAMES_DROPPED: u32 = 8;
    pub const H264_DECODES: u32 = 9;
    pub const H264_US_TOTAL: u32 = 10;
    pub const H264_US_MAX: u32 = 11;
    /// Confirmed EGFX capability version as `major * 10 + minor`; 0 when EGFX is not in use.
    pub const EGFX_VERSION: u32 = 12;
    pub const EGFX_FRAMES: u32 = 13;
    pub const UPDATES_AVC420: u32 = 14;
    pub const UPDATES_AVC444: u32 = 15;
    pub const UPDATES_CLEARCODEC: u32 = 16;
    pub const UPDATES_PLANAR: u32 = 17;
    pub const UPDATES_REMOTEFX: u32 = 18;
    /// RemoteFX Progressive tiles and uncompressed updates, which `ironrdp-egfx` reports alike.
    pub const UPDATES_PROGRESSIVE: u32 = 19;
    /// Bytes of non-EGFX (fast-path bitmap and surface command) graphics traffic.
    pub const FASTPATH_BYTES: u32 = 20;
    /// Lifetime count of undecodable EGFX surface updates dropped by `ironrdp-egfx`.
    pub const EGFX_DROPPED_UPDATES: u32 = 21;
    /// Initial TCP handshake RTT in microseconds.
    pub const CONNECT_RTT_US: u32 = 22;
    pub const COUNT: u32 = 23;
}

struct SessionStats {
    values: [AtomicU64; stat::COUNT as usize],
}

static STATS: SessionStats = SessionStats {
    values: [const { AtomicU64::new(0) }; stat::COUNT as usize],
};

fn micros(duration: Duration) -> u64 {
    u64::try_from(duration.as_micros()).unwrap_or(u64::MAX)
}

fn add(id: u32, value: u64) {
    STATS.values[id as usize].fetch_add(value, Ordering::Relaxed);
}

fn max(id: u32, value: u64) {
    STATS.values[id as usize].fetch_max(value, Ordering::Relaxed);
}

pub(crate) fn reset_session_stats() {
    for value in &STATS.values {
        value.store(0, Ordering::Relaxed);
    }
}

pub(crate) fn record_pdu(bytes: usize, process_time: Duration, fastpath: bool) {
    let us = micros(process_time);
    add(stat::BYTES_RECEIVED, bytes as u64);
    if fastpath {
        add(stat::FASTPATH_BYTES, bytes as u64);
    }
    add(stat::PDUS, 1);
    add(stat::PDU_PROCESS_US_TOTAL, us);
    max(stat::PDU_PROCESS_US_MAX, us);
}

pub(crate) fn record_h264_decode(decode_time: Duration) {
    let us = micros(decode_time);
    add(stat::H264_DECODES, 1);
    add(stat::H264_US_TOTAL, us);
    max(stat::H264_US_MAX, us);
}

pub(crate) fn record_egfx_version(version: u64) {
    STATS.values[stat::EGFX_VERSION as usize].store(version, Ordering::Relaxed);
}

pub(crate) fn record_egfx_frame() {
    add(stat::EGFX_FRAMES, 1);
}

pub(crate) fn record_egfx_dropped_updates(total: u64) {
    STATS.values[stat::EGFX_DROPPED_UPDATES as usize].store(total, Ordering::Relaxed);
}

pub(crate) fn record_connect_rtt(rtt: Duration) {
    STATS.values[stat::CONNECT_RTT_US as usize].store(micros(rtt), Ordering::Relaxed);
}

/// Counts one decoded EGFX update; `kind` is one of the `stat::UPDATES_*` ids.
pub(crate) fn record_egfx_update(kind: u32) {
    if (stat::UPDATES_AVC420..=stat::UPDATES_PROGRESSIVE).contains(&kind) {
        add(kind, 1);
    }
}

pub(crate) fn record_frame_published() {
    add(stat::FRAMES_PUBLISHED, 1);
}

/// Records one native surface presentation attempt.
pub fn record_frame_presented(present_time: Duration, presented: bool) {
    let us = micros(present_time);
    if presented {
        add(stat::FRAMES_PRESENTED, 1);
    }
    add(stat::PRESENT_US_TOTAL, us);
    max(stat::PRESENT_US_MAX, us);
}

/// Records a queued frame replaced by a newer one before it was presented.
pub fn record_frame_dropped() {
    add(stat::FRAMES_DROPPED, 1);
}

/// Returns a counter by id; `*_MAX` counters reset to zero on read.
pub fn session_stat(id: u32) -> u64 {
    let Some(value) = STATS.values.get(id as usize) else {
        return 0;
    };
    match id {
        stat::PDU_PROCESS_US_MAX | stat::PRESENT_US_MAX | stat::H264_US_MAX => {
            value.swap(0, Ordering::Relaxed)
        }
        _ => value.load(Ordering::Relaxed),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn counters_accumulate_and_max_resets_on_read() {
        reset_session_stats();
        record_pdu(100, Duration::from_micros(300), true);
        record_pdu(50, Duration::from_micros(900), false);
        record_egfx_version(107);
        record_egfx_frame();
        record_egfx_dropped_updates(3);
        record_connect_rtt(Duration::from_micros(2500));
        record_egfx_update(stat::UPDATES_AVC420);
        record_egfx_update(stat::FASTPATH_BYTES);
        record_frame_published();
        record_frame_presented(Duration::from_micros(200), true);
        record_frame_presented(Duration::from_micros(50), false);
        record_frame_dropped();
        record_h264_decode(Duration::from_micros(700));

        assert_eq!(session_stat(stat::BYTES_RECEIVED), 150);
        assert_eq!(session_stat(stat::PDUS), 2);
        assert_eq!(session_stat(stat::PDU_PROCESS_US_TOTAL), 1200);
        assert_eq!(session_stat(stat::PDU_PROCESS_US_MAX), 900);
        assert_eq!(session_stat(stat::PDU_PROCESS_US_MAX), 0);
        // Other unit tests publish frames concurrently through `flush_staged_frame`.
        assert!(session_stat(stat::FRAMES_PUBLISHED) >= 1);
        assert_eq!(session_stat(stat::FRAMES_PRESENTED), 1);
        assert_eq!(session_stat(stat::PRESENT_US_TOTAL), 250);
        assert_eq!(session_stat(stat::FRAMES_DROPPED), 1);
        assert_eq!(session_stat(stat::H264_DECODES), 1);
        assert_eq!(session_stat(stat::H264_US_TOTAL), 700);
        assert_eq!(session_stat(stat::H264_US_MAX), 700);
        assert_eq!(session_stat(stat::H264_US_MAX), 0);
        assert_eq!(session_stat(stat::FASTPATH_BYTES), 100);
        assert_eq!(session_stat(stat::EGFX_VERSION), 107);
        assert_eq!(session_stat(stat::EGFX_FRAMES), 1);
        assert_eq!(session_stat(stat::EGFX_DROPPED_UPDATES), 3);
        assert_eq!(session_stat(stat::CONNECT_RTT_US), 2500);
        assert_eq!(session_stat(stat::UPDATES_AVC420), 1);
        assert_eq!(session_stat(stat::COUNT), 0);
    }
}
