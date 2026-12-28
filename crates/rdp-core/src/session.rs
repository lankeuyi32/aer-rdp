use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant};

use ironrdp_core::{Decode as _, ReadCursor};
use ironrdp_displaycontrol::pdu::MonitorLayoutEntry;
use ironrdp_dvc::DrdynvcClient;
use ironrdp_egfx::client::GraphicsPipelineClient;
use ironrdp_pdu::Action;
use ironrdp_pdu::fast_path::{FastPathHeader, FastPathUpdatePdu, UpdateCode};
use ironrdp_pdu::surface_commands::{FrameAction, SurfaceCommand};
use ironrdp_session::{ActiveStage, ActiveStageBuilder, ActiveStageOutput};
use ironrdp_svc::SvcProcessorMessages;
use ironrdp_tokio::FramedWrite;
use tokio::io::AsyncWriteExt;
use tokio::sync::{Notify, mpsc};
use tracing::{debug, trace, warn};

use crate::audio::AudioJitterBuffer;
use crate::audio_output::ActiveAudioBuffer;
use crate::connector::{ConnectedSession, connect_and_activate, run_deactivation_reactivation};
use crate::frame_present::{
    ActiveFramebuffer, get_global_frame_present_sink, retained_frame_for,
};
use crate::framebuffer::{DirtyRect, DirtyRegions, Framebuffer, PublishedFramebuffer};
use crate::input::InputController;
use crate::rdpsnd::{ActiveAudioRoute, AerRdpsndProcessor};
use crate::types::{
    AudioReadStats, AuthCredentials, BandwidthMode, CertInfo, CertTrustDecision, ConnectConfig,
    CoreError, SessionCommand, SessionEvent, SessionState,
};

#[derive(Clone)]
pub struct SessionHandle {
    cmd_tx: mpsc::UnboundedSender<SessionCommand>,
    framebuffer: Arc<RwLock<PublishedFramebuffer>>,
    audio_buffer: Arc<Mutex<AudioJitterBuffer>>,
    cert_info: Arc<RwLock<Option<CertInfo>>>,
}

impl SessionHandle {
    pub fn submit_cert_decision(&self, decision: CertTrustDecision) -> Result<(), CoreError> {
        self.cmd_tx
            .send(SessionCommand::SubmitCertDecision(decision))
            .map_err(|_| CoreError::ChannelClosed)
    }

    pub fn submit_credentials(&self, creds: AuthCredentials) -> Result<(), CoreError> {
        self.cmd_tx
            .send(SessionCommand::SubmitCredentials(creds))
            .map_err(|_| CoreError::ChannelClosed)
    }

    pub fn send_pointer_event(
        &self,
        x: u16,
        y: u16,
        button_mask: u8,
        down: bool,
        wheel_delta: i16,
    ) -> Result<(), CoreError> {
        self.send_pointer_event_hv(x, y, button_mask, down, wheel_delta, 0)
    }

    pub fn send_pointer_event_hv(
        &self,
        x: u16,
        y: u16,
        button_mask: u8,
        down: bool,
        wheel_delta_v: i16,
        wheel_delta_h: i16,
    ) -> Result<(), CoreError> {
        self.cmd_tx
            .send(SessionCommand::SendPointer {
                x,
                y,
                button_mask,
                down,
                wheel_delta_v,
                wheel_delta_h,
            })
            .map_err(|_| CoreError::ChannelClosed)
    }

    pub fn send_scancode(&self, code: u8, extended: bool, down: bool) -> Result<(), CoreError> {
        self.cmd_tx
            .send(SessionCommand::SendScancode {
                code,
                extended,
                down,
            })
            .map_err(|_| CoreError::ChannelClosed)
    }

    pub fn send_unicode(&self, code_unit: u16, down: bool) -> Result<(), CoreError> {
        self.cmd_tx
            .send(SessionCommand::SendUnicode { code_unit, down })
            .map_err(|_| CoreError::ChannelClosed)
    }

    pub fn set_audio_mute(&self, muted: bool) -> Result<(), CoreError> {
        self.cmd_tx
            .send(SessionCommand::SetAudioMute(muted))
            .map_err(|_| CoreError::ChannelClosed)
    }

    pub fn set_audio_volume(&self, volume: f32) -> Result<(), CoreError> {
        self.cmd_tx
            .send(SessionCommand::SetAudioVolume(volume))
            .map_err(|_| CoreError::ChannelClosed)
    }

    pub fn resize_display(
        &self,
        width: u16,
        height: u16,
        scale_factor: u32,
    ) -> Result<(), CoreError> {
        self.cmd_tx
            .send(SessionCommand::ResizeDisplay {
                width,
                height,
                scale_factor,
            })
            .map_err(|_| CoreError::ChannelClosed)
    }

    pub fn disconnect(&self) -> Result<(), CoreError> {
        self.cmd_tx
            .send(SessionCommand::Disconnect)
            .map_err(|_| CoreError::ChannelClosed)
    }

    pub fn snapshot_rgba(&self) -> (u16, u16, Vec<u8>) {
        let fb = self.framebuffer.read().expect("framebuffer lock");
        if fb.is_ready() {
            return (fb.width(), fb.height(), fb.data().to_vec());
        }
        drop(fb);
        if let Some(frame) = retained_frame_for(&self.framebuffer) {
            return frame;
        }
        let fb = self.framebuffer.read().expect("framebuffer lock");
        (fb.width(), fb.height(), fb.data().to_vec())
    }

    pub fn with_framebuffer_rgba<R>(&self, f: impl FnOnce(u16, u16, &[u8]) -> R) -> R {
        let fb = self.framebuffer.read().expect("framebuffer lock");
        if fb.is_ready() {
            return f(fb.width(), fb.height(), fb.data());
        }
        drop(fb);
        if let Some((w, h, rgba)) = retained_frame_for(&self.framebuffer) {
            return f(w, h, &rgba);
        }
        let fb = self.framebuffer.read().expect("framebuffer lock");
        f(fb.width(), fb.height(), fb.data())
    }

    /// Drains pending damage and reads its pixels under the same lock as frame publication.
    pub fn with_framebuffer_patch<R>(
        &self,
        force_full: bool,
        read: impl FnOnce(u16, u16, &[u8], DirtyRect) -> Option<R>,
    ) -> Option<R> {
        {
            let mut fb = self.framebuffer.write().ok()?;
            if let Some(rect) = fb.take_dirty(force_full) {
                return read(fb.width(), fb.height(), fb.data(), rect);
            }
            if !force_full || fb.is_ready() {
                return None;
            }
        }
        if let Some((w, h, rgba)) = retained_frame_for(&self.framebuffer) {
            return read(w, h, &rgba, DirtyRect { x: 0, y: 0, w, h });
        }
        // Re-check in case a concurrent sink detach flushed the latest frame into `fb`.
        let mut fb = self.framebuffer.write().ok()?;
        let rect = fb.take_dirty(force_full)?;
        read(fb.width(), fb.height(), fb.data(), rect)
    }

    pub fn framebuffer_sha256_hex(&self) -> String {
        let fb = self.framebuffer.read().expect("framebuffer lock");
        if fb.is_ready() {
            return fb.sha256_hex();
        }
        drop(fb);
        if let Some((_, _, rgba)) = retained_frame_for(&self.framebuffer) {
            return crate::cert_sha256_hex(&rgba);
        }
        let fb = self.framebuffer.read().expect("framebuffer lock");
        fb.sha256_hex()
    }

    pub fn cert_info(&self) -> Option<CertInfo> {
        self.cert_info.read().expect("cert_info lock").clone()
    }

    pub fn audio_buffer(&self) -> Arc<Mutex<AudioJitterBuffer>> {
        Arc::clone(&self.audio_buffer)
    }

    pub fn read_pcm_frames(
        &self,
        out: &mut [u8],
        frames_played_since_last_read: usize,
    ) -> AudioReadStats {
        let mut jb = self.audio_buffer.lock().expect("audio_buffer lock");
        jb.read_pcm_frames(out, frames_played_since_last_read)
    }
}

pub fn connect(
    config: ConnectConfig,
    initial_creds: Option<AuthCredentials>,
) -> Result<(SessionHandle, mpsc::UnboundedReceiver<SessionEvent>), CoreError> {
    config.validate()?;

    let (aligned_w, clamped_h) = config.aligned_dimensions();
    let confirm_notify = Arc::new(Notify::new());
    let audio_buffer = Arc::new(Mutex::new(AudioJitterBuffer::new(Arc::clone(
        &confirm_notify,
    ))));
    let framebuffer = Arc::new(RwLock::new(PublishedFramebuffer::new(aligned_w, clamped_h)));
    let cert_info_slot = Arc::new(RwLock::new(None));

    let (cmd_tx, cmd_rx) = mpsc::unbounded_channel();
    let (event_tx, event_rx) = mpsc::unbounded_channel();

    let handle = SessionHandle {
        cmd_tx,
        framebuffer: Arc::clone(&framebuffer),
        audio_buffer: Arc::clone(&audio_buffer),
        cert_info: Arc::clone(&cert_info_slot),
    };

    tokio::spawn(run_session_task(
        config,
        initial_creds,
        framebuffer,
        audio_buffer,
        confirm_notify,
        cert_info_slot,
        cmd_rx,
        event_tx,
    ));

    Ok((handle, event_rx))
}

/// Non-mutating scan of a Fast-Path server payload to detect `UpdateCode::Synchronize`
/// or `SurfaceCommand::FrameMarker(FrameAction::End)` which `ironrdp-session` otherwise ignores.
fn scan_fastpath_frame_sync(payload: &[u8]) -> bool {
    let mut cursor = ReadCursor::new(payload);
    let Ok(header) = FastPathHeader::decode(&mut cursor) else {
        return false;
    };
    let data_len = header.data_length.min(cursor.len());
    let mut inner = ReadCursor::new(cursor.read_slice(data_len));
    while !inner.is_empty() {
        let Ok(update) = FastPathUpdatePdu::decode(&mut inner) else {
            break;
        };
        if update.update_code == UpdateCode::Synchronize {
            return true;
        }
        if update.update_code == UpdateCode::SurfaceCommands && update.compression_flags.is_none() {
            let mut cmd_cur = ReadCursor::new(update.data);
            while cmd_cur.len() >= 2 {
                let Ok(cmd) = SurfaceCommand::decode(&mut cmd_cur) else {
                    break;
                };
                if let SurfaceCommand::FrameMarker(marker) = cmd
                    && marker.frame_action == FrameAction::End
                {
                    return true;
                }
            }
        }
    }
    false
}

#[derive(Default)]
struct CursorTracker {
    x: u16,
    y: u16,
    visible: bool,
    hotspot_x: u16,
    hotspot_y: u16,
    width: u16,
    height: u16,
    rgba_pixels: Vec<u8>,
}

impl CursorTracker {
    fn emit(&self, event_tx: &mpsc::UnboundedSender<SessionEvent>) {
        let _ = event_tx.send(SessionEvent::CursorUpdated {
            x: self.x,
            y: self.y,
            visible: self.visible,
            hotspot_x: self.hotspot_x,
            hotspot_y: self.hotspot_y,
            width: self.width,
            height: self.height,
            rgba_pixels: self.rgba_pixels.clone(),
        });
    }
}

#[derive(Default)]
struct StagedFrame {
    dirty: DirtyRegions,
    deadline: Option<tokio::time::Instant>,
    announce_resize: bool,
    has_presented_directly: bool,
    last_frame_presented_directly: bool,
}

fn flush_staged_frame(
    staged: &mut StagedFrame,
    decode_fb: &Framebuffer,
    published_fb: &ActiveFramebuffer,
    event_tx: &mpsc::UnboundedSender<SessionEvent>,
    session_start: Instant,
    frame_sync: bool,
) {
    staged.deadline = None;
    let presentation_ms = session_start.elapsed().as_millis() as u64;
    let emit = |rect: DirtyRect, frame_sync| {
        let _ = event_tx.send(SessionEvent::FrameUpdated {
            dirty_x: rect.x,
            dirty_y: rect.y,
            dirty_w: rect.w,
            dirty_h: rect.h,
            width: decode_fb.width(),
            height: decode_fb.height(),
            frame_sync,
            presentation_ms,
        });
    };
    if staged.dirty.is_empty() {
        // The fallback path uses sync-only notifications for timing.
        if frame_sync
            && !staged.announce_resize
            && (!staged.last_frame_presented_directly || get_global_frame_present_sink().is_none())
        {
            emit(
                DirtyRect {
                    x: 0,
                    y: 0,
                    w: 0,
                    h: 0,
                },
                true,
            );
        }
        return;
    }

    crate::stats::record_frame_published();
    let (full, presented_directly) = published_fb.publish(decode_fb, staged.dirty.as_slice());
    staged.last_frame_presented_directly = presented_directly;
    if std::mem::take(&mut staged.announce_resize) {
        let _ = event_tx.send(SessionEvent::SessionStateChanged(SessionState::Active {
            width: decode_fb.width(),
            height: decode_fb.height(),
        }));
    }
    if presented_directly {
        if !staged.has_presented_directly || full.is_some() {
            emit(
                DirtyRect {
                    x: 0,
                    y: 0,
                    w: decode_fb.width(),
                    h: decode_fb.height(),
                },
                frame_sync,
            );
        }
        staged.has_presented_directly = true;
    } else {
        let rects = full
            .as_ref()
            .map_or(staged.dirty.as_slice(), std::slice::from_ref);
        for (index, &rect) in rects.iter().enumerate() {
            emit(rect, frame_sync && index + 1 == rects.len());
        }
    }
    staged.dirty.clear();
}

async fn await_optional_instant(deadline: Option<tokio::time::Instant>) {
    match deadline {
        Some(ts) => tokio::time::sleep_until(ts).await,
        None => std::future::pending().await,
    }
}

#[allow(clippy::too_many_arguments)]
async fn run_session_task(
    config: ConnectConfig,
    initial_creds: Option<AuthCredentials>,
    framebuffer: Arc<RwLock<PublishedFramebuffer>>,
    audio_buffer: Arc<Mutex<AudioJitterBuffer>>,
    confirm_notify: Arc<Notify>,
    cert_info_slot: Arc<RwLock<Option<CertInfo>>>,
    mut cmd_rx: mpsc::UnboundedReceiver<SessionCommand>,
    event_tx: mpsc::UnboundedSender<SessionEvent>,
) {
    let _ = event_tx.send(SessionEvent::SessionStateChanged(SessionState::Connecting));

    let ConnectedSession {
        mut framed,
        mut connection_result,
        cert_info,
        rdpsnd_core,
    } = match connect_and_activate(
        &config,
        initial_creds,
        Arc::clone(&audio_buffer),
        &event_tx,
        &mut cmd_rx,
    )
    .await
    {
        Ok(conn) => conn,
        Err(err) => {
            if let CoreError::CertMismatch { ref cert_info, .. } = err
                && let Ok(mut guard) = cert_info_slot.write()
            {
                *guard = Some((**cert_info).clone());
            }
            let _ = event_tx.send(SessionEvent::SessionStateChanged(
                SessionState::Disconnected {
                    reason: err.to_string(),
                    clean: false,
                },
            ));
            return;
        }
    };

    if let Ok(mut guard) = cert_info_slot.write() {
        *guard = Some(cert_info);
    }

    let mut cur_width = connection_result.desktop_size.width;
    let mut cur_height = connection_result.desktop_size.height;
    let mut cur_scale_factor = MonitorLayoutEntry::adjust_desktop_scale_factor(config.scale_factor);
    let mut decode_fb = Framebuffer::new(cur_width, cur_height);
    let framebuffer = ActiveFramebuffer::new(framebuffer);
    let _active_audio = ActiveAudioBuffer::register(Arc::clone(&audio_buffer));

    let mut input_ctrl = InputController::new(cur_width, cur_height);
    let mut cursor = CursorTracker {
        visible: true,
        ..Default::default()
    };

    let mut active_stage: ActiveStage = ActiveStageBuilder {
        static_channels: std::mem::take(&mut connection_result.static_channels),
        user_channel_id: connection_result.user_channel_id,
        io_channel_id: connection_result.io_channel_id,
        message_channel_id: connection_result.message_channel_id,
        share_id: connection_result.share_id,
        compression_type: connection_result.compression_type,
        enable_server_pointer: connection_result.enable_server_pointer,
        pointer_software_rendering: connection_result.pointer_software_rendering,
    }
    .build();

    let session_start = Instant::now();
    crate::stats::reset_session_stats();
    let _ = event_tx.send(SessionEvent::SessionStateChanged(SessionState::Active {
        width: cur_width,
        height: cur_height,
    }));

    let mut staged = StagedFrame::default();
    let mut has_frame_markers = false;
    let mut pending_resize: Option<(u16, u16, u32)> = None;
    let mut last_resize_sent: Option<(u32, u32, u32)> = None;
    const MAX_CONSECUTIVE_PRIORITY_CMDS: u8 = 8;
    let mut deferred_cmd: Option<SessionCommand> = None;
    let mut consecutive_priority_cmds: u8 = 0;

    loop {
        // A ready socket or command queue must not delay an expired frame deadline.
        if staged
            .deadline
            .is_some_and(|deadline| deadline <= tokio::time::Instant::now())
        {
            flush_staged_frame(
                &mut staged,
                &decode_fb,
                &framebuffer,
                &event_tx,
                session_start,
                false,
            );
        }
        // Prioritize queued local input over socket reads up to a small burst cap
        // so bulk text pastes / wheel bursts cannot starve incoming PDUs, and always
        // detect when all SessionHandles have been dropped.
        if deferred_cmd.is_none() && consecutive_priority_cmds < MAX_CONSECUTIVE_PRIORITY_CMDS {
            match cmd_rx.try_recv() {
                Ok(cmd) => deferred_cmd = Some(cmd),
                Err(mpsc::error::TryRecvError::Empty) => {}
                Err(mpsc::error::TryRecvError::Disconnected) => break,
            }
        }
        let allow_pdu_read =
            deferred_cmd.is_none() || consecutive_priority_cmds >= MAX_CONSECUTIVE_PRIORITY_CMDS;
        tokio::select! {
            biased;

            _ = confirm_notify.notified() => {
                let confirms = {
                    let mut jb = audio_buffer.lock().expect("audio_buffer lock");
                    jb.drain_ready_confirms()
                };
                if !confirms.is_empty() {
                    let count = confirms.len() as u64;
                    let route = rdpsnd_core
                        .as_ref()
                        .and_then(|c| c.lock().ok().map(|g| g.active_route()))
                        .unwrap_or_default();

                    let encoded_res = match route {
                        ActiveAudioRoute::StaticSvc => {
                            let svc_msgs = SvcProcessorMessages::<AerRdpsndProcessor>::new(
                                AerRdpsndProcessor::wrap_wave_confirms(confirms),
                            );
                            active_stage
                                .process_svc_processor_messages(svc_msgs)
                                .map_err(|e| e.to_string())
                        }
                        ActiveAudioRoute::Dvc { channel_id } => {
                            AerRdpsndProcessor::wrap_dvc_wave_confirms(channel_id, confirms)
                                .map_err(|e| e.to_string())
                                .and_then(|svc_msgs| {
                                    active_stage
                                        .process_svc_processor_messages(
                                            SvcProcessorMessages::<DrdynvcClient>::new(svc_msgs),
                                        )
                                        .map_err(|e| e.to_string())
                                })
                        }
                    };

                    match encoded_res {
                        Ok(bytes) => {
                            trace!(count, ?route, bytes_len = bytes.len(), "sending playout-paced SNDC_WAVECONFIRM");
                            if let Err(err) = framed.write_all(&bytes).await {
                                warn!(error = %err, "failed writing WaveConfirm");
                            } else if let Ok(mut jb) = audio_buffer.lock() {
                                jb.mark_confirms_sent(count);
                            }
                        }
                        Err(err) => {
                            warn!(error = %err, ?route, "failed encoding WaveConfirm");
                        }
                    }
                }
            }

            pdu_res = framed.read_pdu(), if allow_pdu_read => {
                consecutive_priority_cmds = 0;
                match pdu_res {
                    Ok((action, frame)) => {
                        let prescan_sync = if action == Action::FastPath {
                            scan_fastpath_frame_sync(&frame)
                        } else {
                            false
                        };

                        // An EGFX reset can clear the decode buffer without changing its size or
                        // emitting damage. Publish any staged legacy pixels before such a PDU.
                        if action == Action::X224
                            && !staged.dirty.is_empty()
                            && active_stage.get_dvc::<GraphicsPipelineClient>().is_some()
                        {
                            flush_staged_frame(
                                &mut staged,
                                &decode_fb,
                                &framebuffer,
                                &event_tx,
                                session_start,
                                false,
                            );
                        }
                        let process_started = Instant::now();
                        let outputs = active_stage.process(
                            decode_fb.image_mut(), action, &frame, framed.last_read_at(),
                        );
                        crate::stats::record_pdu(
                            frame.len(),
                            process_started.elapsed(),
                            action == Action::FastPath,
                        );

                        if let Some((new_w, new_h)) = decode_fb.sync_dimensions_from_image() {
                            cur_width = new_w;
                            cur_height = new_h;
                            last_resize_sent = None;
                            staged.dirty.clear();
                            staged.deadline = None;
                            staged.announce_resize = true;
                            input_ctrl.set_desktop_size(new_w, new_h);
                        }

                        let outputs = match outputs {
                            Ok(o) => o,
                            Err(err) => {
                                flush_staged_frame(
                                    &mut staged,
                                    &decode_fb,
                                    &framebuffer,
                                    &event_tx,
                                    session_start,
                                    false,
                                );
                                let _ = event_tx.send(SessionEvent::SessionStateChanged(
                                    SessionState::Disconnected {
                                        reason: err.to_string(),
                                        clean: false,
                                    },
                                ));
                                break;
                            }
                        };

                        let mut terminate_reason: Option<String> = None;
                        let mut do_deactivate = false;
                        let mut saw_fastpath_frame_ack = false;
                        let mut saw_graphics_in_pdu = false;
                        for rect in active_stage.take_damage_regions() {
                            if let Some(damage) = decode_fb.clamp_rect(&rect) {
                                staged.dirty.add(damage);
                                saw_graphics_in_pdu = true;
                            }
                        }

                        for out in outputs {
                            match out {
                                ActiveStageOutput::ResponseFrame(bytes) => {
                                    if !bytes.is_empty() {
                                        if action == Action::FastPath {
                                            saw_fastpath_frame_ack = true;
                                            has_frame_markers = true;
                                        }
                                        if let Err(err) = framed.write_all(&bytes).await {
                                            terminate_reason = Some(err.to_string());
                                            break;
                                        }
                                    }
                                }
                                ActiveStageOutput::PointerBitmap(ptr) => {
                                    cursor.visible = true;
                                    cursor.width = ptr.width;
                                    cursor.height = ptr.height;
                                    cursor.hotspot_x = ptr.hotspot_x;
                                    cursor.hotspot_y = ptr.hotspot_y;
                                    cursor.rgba_pixels = ptr.bitmap_data.clone();
                                    cursor.emit(&event_tx);
                                }
                                ActiveStageOutput::PointerPosition { x, y } => {
                                    cursor.x = x;
                                    cursor.y = y;
                                    cursor.emit(&event_tx);
                                }
                                ActiveStageOutput::PointerDefault => {
                                    cursor.visible = true;
                                    cursor.width = 0;
                                    cursor.height = 0;
                                    cursor.rgba_pixels.clear();
                                    cursor.emit(&event_tx);
                                }
                                ActiveStageOutput::PointerHidden => {
                                    cursor.visible = false;
                                    cursor.emit(&event_tx);
                                }
                                ActiveStageOutput::DeactivateAll => {
                                    do_deactivate = true;
                                }
                                ActiveStageOutput::Terminate(reason) => {
                                    terminate_reason = Some(reason.description());
                                }
                                _ => {}
                            }
                        }

                        if active_stage.take_bitmap_recovery_request()
                            && terminate_reason.is_none()
                            && !do_deactivate
                        {
                            match active_stage.request_full_redraw(
                                cur_width,
                                cur_height,
                                connection_result.refresh_rect_support,
                                connection_result.suppress_output_support,
                            ) {
                                Ok(frames) => {
                                    for bytes in frames {
                                        if let Err(err) = framed.write_all(&bytes).await {
                                            terminate_reason = Some(err.to_string());
                                            break;
                                        }
                                    }
                                }
                                Err(err) => warn!(error = %err, "failed to encode bitmap recovery request"),
                            }
                        }

                        if action == Action::X224
                            && terminate_reason.is_none()
                            && !do_deactivate
                            && pending_resize.is_some()
                            && active_stage.display_control_ready() == Some(true)
                            && let Some((w, h, scale)) = pending_resize.take()
                            && let Err(err) = try_send_display_resize(
                                &mut active_stage,
                                &mut framed,
                                cur_width,
                                cur_height,
                                &mut cur_scale_factor,
                                w,
                                h,
                                scale,
                                &mut pending_resize,
                                &mut last_resize_sent,
                            )
                            .await
                        {
                            terminate_reason = Some(err.to_string());
                        }

                        let frame_complete = prescan_sync
                            || saw_fastpath_frame_ack
                            || (action == Action::X224 && saw_graphics_in_pdu);
                        if frame_complete {
                            flush_staged_frame(
                                &mut staged,
                                &decode_fb,
                                &framebuffer,
                                &event_tx,
                                session_start,
                                prescan_sync || saw_fastpath_frame_ack,
                            );
                        } else if !staged.dirty.is_empty() && staged.deadline.is_none() {
                            let hold_ms = match config.bandwidth_mode {
                                BandwidthMode::HighQuality => {
                                    if has_frame_markers { 2 } else { 1 }
                                }
                                BandwidthMode::Balanced | BandwidthMode::LowBandwidth => {
                                    if has_frame_markers { 8 } else { 4 }
                                }
                            };
                            staged.deadline =
                                Some(tokio::time::Instant::now() + Duration::from_millis(hold_ms));
                        }

                        if let Some(reason) = terminate_reason {
                            flush_staged_frame(
                                &mut staged,
                                &decode_fb,
                                &framebuffer,
                                &event_tx,
                                session_start,
                                false,
                            );
                            let (mut stream, _) = framed.into_inner();
                            let _ = stream.shutdown().await;
                            let _ = event_tx.send(SessionEvent::SessionStateChanged(
                                SessionState::Disconnected { reason, clean: true },
                            ));
                            break;
                        }

                        if do_deactivate {
                            flush_staged_frame(
                                &mut staged,
                                &decode_fb,
                                &framebuffer,
                                &event_tx,
                                session_start,
                                false,
                            );
                            has_frame_markers = false;
                            let _ = event_tx.send(SessionEvent::SessionStateChanged(
                                SessionState::Reactivating,
                            ));
                            match run_deactivation_reactivation(
                                &mut framed,
                                &mut connection_result.activation_factory,
                            )
                            .await
                            {
                                Ok((new_w, new_h, new_share_id)) => {
                                    active_stage.set_share_id(new_share_id);
                                    last_resize_sent = None;
                                    if new_w != cur_width || new_h != cur_height {
                                        cur_width = new_w;
                                        cur_height = new_h;
                                        decode_fb.resize(new_w, new_h);
                                        staged.announce_resize = true;
                                        input_ctrl.set_desktop_size(new_w, new_h);
                                    }
                                    if !staged.announce_resize {
                                        let _ = event_tx.send(SessionEvent::SessionStateChanged(
                                            SessionState::Active {
                                                width: cur_width,
                                                height: cur_height,
                                            },
                                        ));
                                    }
                                }
                                Err(err) => {
                                    let (mut stream, _) = framed.into_inner();
                                    let _ = stream.shutdown().await;
                                    let _ = event_tx.send(SessionEvent::SessionStateChanged(
                                        SessionState::Disconnected {
                                            reason: err.to_string(),
                                            clean: false,
                                        },
                                    ));
                                    break;
                                }
                            }
                        }
                    }
                    Err(err) => {
                        flush_staged_frame(
                            &mut staged,
                            &decode_fb,
                            &framebuffer,
                            &event_tx,
                            session_start,
                            false,
                        );
                        debug!(error = %err, "socket read ended");
                        let _ = event_tx.send(SessionEvent::SessionStateChanged(
                            SessionState::Disconnected {
                                reason: err.to_string(),
                                clean: false,
                            },
                        ));
                        break;
                    }
                }
            }

            cmd = async {
                if let Some(c) = deferred_cmd.take() {
                    Some(c)
                } else {
                    cmd_rx.recv().await
                }
            } => {
                let Some(cmd) = cmd else {
                    break;
                };
                consecutive_priority_cmds = consecutive_priority_cmds.saturating_add(1);
                match cmd {
                    SessionCommand::SendPointer {
                        mut x,
                        mut y,
                        button_mask,
                        down,
                        wheel_delta_v,
                        wheel_delta_h,
                    } => {
                        // Coalesce queued pure pointer-move/drag updates with identical button state
                        // so 240Hz touch drags never lag behind the user's finger.
                        if wheel_delta_v == 0 && wheel_delta_h == 0 {
                            while let Ok(next_cmd) = cmd_rx.try_recv() {
                                match next_cmd {
                                    SessionCommand::SendPointer {
                                        x: nx,
                                        y: ny,
                                        button_mask: nmask,
                                        down: ndown,
                                        wheel_delta_v: 0,
                                        wheel_delta_h: 0,
                                    } if nmask == button_mask && ndown == down => {
                                        x = nx;
                                        y = ny;
                                    }
                                    other => {
                                        deferred_cmd = Some(other);
                                        break;
                                    }
                                }
                            }
                        }
                        let events = input_ctrl.pointer_events(
                            x,
                            y,
                            button_mask,
                            down,
                            wheel_delta_v,
                            wheel_delta_h,
                        );
                        if !events.is_empty()
                            && let Err(err) = send_fastpath_input(&mut active_stage, &mut decode_fb, &mut framed, &events).await
                        {
                            warn!(error = %err, "failed to send pointer input");
                        }
                    }
                    SessionCommand::SendScancode { code, extended, down } => {
                        let events = input_ctrl.scancode_events(code, extended, down);
                        if !events.is_empty()
                            && let Err(err) = send_fastpath_input(&mut active_stage, &mut decode_fb, &mut framed, &events).await
                        {
                            warn!(error = %err, "failed to send scancode input");
                        }
                    }
                    SessionCommand::SendUnicode { code_unit, down } => {
                        let events = input_ctrl.unicode_events(code_unit, down);
                        if !events.is_empty()
                            && let Err(err) = send_fastpath_input(&mut active_stage, &mut decode_fb, &mut framed, &events).await
                        {
                            warn!(error = %err, "failed to send unicode input");
                        }
                    }
                    SessionCommand::SetAudioMute(muted) => {
                        if let Ok(mut jb) = audio_buffer.lock() {
                            jb.set_muted(muted);
                        }
                    }
                    SessionCommand::SetAudioVolume(vol) => {
                        if let Ok(mut jb) = audio_buffer.lock() {
                            jb.set_user_volume(vol);
                        }
                    }
                    SessionCommand::ResizeDisplay {
                        mut width,
                        mut height,
                        mut scale_factor,
                    } => {
                        while let Ok(next_cmd) = cmd_rx.try_recv() {
                            match next_cmd {
                                SessionCommand::ResizeDisplay {
                                    width: nw,
                                    height: nh,
                                    scale_factor: nscale,
                                } => {
                                    width = nw;
                                    height = nh;
                                    scale_factor = nscale;
                                }
                                other => {
                                    deferred_cmd = Some(other);
                                    break;
                                }
                            }
                        }
                        if let Err(err) = try_send_display_resize(
                            &mut active_stage,
                            &mut framed,
                            cur_width,
                            cur_height,
                            &mut cur_scale_factor,
                            width,
                            height,
                            scale_factor,
                            &mut pending_resize,
                            &mut last_resize_sent,
                        )
                        .await
                        {
                            warn!(error = %err, "failed to send display resize");
                        }
                    }
                    SessionCommand::Disconnect => {
                        flush_staged_frame(
                            &mut staged,
                            &decode_fb,
                            &framebuffer,
                            &event_tx,
                            session_start,
                            false,
                        );
                        let released = input_ctrl.release_all();
                        if !released.is_empty() {
                            let _ = send_fastpath_input(&mut active_stage, &mut decode_fb, &mut framed, &released).await;
                        }

                        if let Ok(outputs) = active_stage.graceful_shutdown() {
                            for out in outputs {
                                if let ActiveStageOutput::ResponseFrame(bytes) = out {
                                    let _ = framed.write_all(&bytes).await;
                                }
                            }
                        }

                        // Await server ShutdownDenied -> DPUM (up to 2 seconds)
                        let mut final_reason = "user initiated disconnect".to_owned();
                        let deadline = tokio::time::sleep(Duration::from_secs(2));
                        tokio::pin!(deadline);
                        loop {
                            tokio::select! {
                                _ = &mut deadline => break,
                                pdu = framed.read_pdu() => {
                                    match pdu {
                                        Ok((action, frame)) => {
                                    let res = active_stage.process(
                                        decode_fb.image_mut(),
                                        action,
                                        &frame,
                                        framed.last_read_at(),
                                    );
                                    if let Ok(outs) = res {
                                        let mut done = false;
                                        for o in outs {
                                            match o {
                                                ActiveStageOutput::ResponseFrame(bytes) => {
                                                    let _ = framed.write_all(&bytes).await;
                                                }
                                                ActiveStageOutput::Terminate(r) => {
                                                    final_reason = r.description();
                                                    done = true;
                                                }
                                                _ => {}
                                            }
                                        }
                                        if done {
                                            break;
                                        }
                                    }
                                        }
                                        Err(_) => break,
                                    }
                                }
                            }
                        }

                        let (mut stream, _) = framed.into_inner();
                        let _ = stream.shutdown().await;
                        let _ = event_tx.send(SessionEvent::SessionStateChanged(
                            SessionState::Disconnected {
                                reason: final_reason,
                                clean: true,
                            },
                        ));
                        break;
                    }
                    SessionCommand::SubmitCertDecision(_)
                    | SessionCommand::SubmitCredentials(_) => {}
                }
            }

            _ = await_optional_instant(staged.deadline), if staged.deadline.is_some() => {
                flush_staged_frame(
                    &mut staged,
                    &decode_fb,
                    &framebuffer,
                    &event_tx,
                    session_start,
                    false,
                );
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
async fn try_send_display_resize(
    active_stage: &mut ActiveStage,
    framed: &mut ironrdp_tokio::TokioFramed<ironrdp_tls::TlsStream<tokio::net::TcpStream>>,
    cur_width: u16,
    cur_height: u16,
    cur_scale_factor: &mut u32,
    width: u16,
    height: u16,
    scale_factor: u32,
    pending_resize: &mut Option<(u16, u16, u32)>,
    last_resize_sent: &mut Option<(u32, u32, u32)>,
) -> Result<bool, CoreError> {
    let (adj_w, adj_h) =
        MonitorLayoutEntry::adjust_display_size(u32::from(width), u32::from(height));
    let adj_scale = MonitorLayoutEntry::adjust_desktop_scale_factor(scale_factor);

    if adj_w == u32::from(cur_width)
        && adj_h == u32::from(cur_height)
        && adj_scale == *cur_scale_factor
    {
        *pending_resize = None;
        *last_resize_sent = None;
        return Ok(true);
    }

    if *last_resize_sent == Some((adj_w, adj_h, adj_scale)) {
        *pending_resize = None;
        return Ok(true);
    }

    match active_stage.display_control_ready() {
        Some(true) => match active_stage.encode_resize(adj_w, adj_h, Some(adj_scale), None) {
            Some(Ok(bytes)) => {
                debug!(
                    width = adj_w,
                    height = adj_h,
                    scale = adj_scale,
                    "sending display resize"
                );
                framed.write_all(&bytes).await?;
                *cur_scale_factor = adj_scale;
                *last_resize_sent = Some((adj_w, adj_h, adj_scale));
                *pending_resize = None;
                Ok(true)
            }
            Some(Err(err)) => {
                warn!(error = %err, adj_w, adj_h, "failed encoding display resize");
                *pending_resize = None;
                Ok(false)
            }
            None => {
                *pending_resize = Some((width, height, scale_factor));
                Ok(false)
            }
        },
        Some(false) => {
            *pending_resize = Some((width, height, scale_factor));
            Ok(false)
        }
        None => {
            *pending_resize = None;
            Ok(false)
        }
    }
}

async fn send_fastpath_input(
    active_stage: &mut ActiveStage,
    decode_fb: &mut Framebuffer,
    framed: &mut ironrdp_tokio::TokioFramed<ironrdp_tls::TlsStream<tokio::net::TcpStream>>,
    events: &[ironrdp_pdu::input::fast_path::FastPathInputEvent],
) -> Result<(), CoreError> {
    let outs = active_stage
        .process_fastpath_input(decode_fb.image_mut(), events)
        .map_err(|e| CoreError::Session(e.to_string()))?;
    for out in outs {
        if let ActiveStageOutput::ResponseFrame(bytes) = out {
            framed.write_all(&bytes).await?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use ironrdp_core::encode_vec;
    use ironrdp_pdu::fast_path::{EncryptionFlags, Fragmentation};

    #[test]
    fn empty_frame_sync_does_not_publish_pixels() {
        let mut staged = StagedFrame::default();
        let decode = Framebuffer::new(16, 16);
        let published =
            ActiveFramebuffer::new(Arc::new(RwLock::new(PublishedFramebuffer::new(16, 16))));
        let (events, mut rx) = mpsc::unbounded_channel();

        flush_staged_frame(
            &mut staged,
            &decode,
            &published,
            &events,
            Instant::now(),
            true,
        );

        assert!(matches!(
            rx.try_recv().unwrap(),
            SessionEvent::FrameUpdated {
                dirty_w: 0,
                dirty_h: 0,
                frame_sync: true,
                ..
            }
        ));
        assert_eq!(published.framebuffer.write().unwrap().take_dirty(true), None);
    }

    static SINK_TEST_LOCK: Mutex<()> = Mutex::new(());

    #[test]
    fn direct_presentation_reports_first_frame_resize_and_fallback() {
        let _serial = SINK_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        use std::sync::atomic::{AtomicBool, Ordering};

        use crate::{FramePresentSink, latest_published_frame, set_global_frame_present_sink};

        struct TestSink {
            framebuffer: Arc<RwLock<PublishedFramebuffer>>,
            succeeds: AtomicBool,
        }

        impl FramePresentSink for TestSink {
            fn present_rgba(
                &self,
                _session_id: u64,
                width: u16,
                height: u16,
                rgba: &[u8],
                _dirty: &[DirtyRect],
            ) -> bool {
                let published = self
                    .framebuffer
                    .try_write()
                    .expect("publication lock released");
                assert_eq!((published.width(), published.height()), (width, height));
                assert_eq!(published.data(), rgba);
                self.succeeds.load(Ordering::Relaxed)
            }
        }

        struct ResetSink;
        impl Drop for ResetSink {
            fn drop(&mut self) {
                set_global_frame_present_sink(None);
            }
        }

        let published =
            ActiveFramebuffer::new(Arc::new(RwLock::new(PublishedFramebuffer::new(16, 16))));
        let sink = Arc::new(TestSink {
            framebuffer: Arc::clone(&published.framebuffer),
            succeeds: AtomicBool::new(true),
        });
        let _reset_sink = ResetSink;
        set_global_frame_present_sink(Some(sink.clone()));

        let mut staged = StagedFrame::default();
        let mut decoded = Framebuffer::new(16, 16);
        let (events, mut rx) = mpsc::unbounded_channel();
        let start = Instant::now();
        let mut publish = |decoded: &Framebuffer| {
            staged.dirty.add(DirtyRect {
                x: 0,
                y: 0,
                w: 1,
                h: 1,
            });
            flush_staged_frame(&mut staged, decoded, &published, &events, start, false);
            rx.try_recv()
        };

        assert!(matches!(
            publish(&decoded),
            Ok(SessionEvent::FrameUpdated { width: 16, .. })
        ));
        assert!(matches!(
            publish(&decoded),
            Err(mpsc::error::TryRecvError::Empty)
        ));

        decoded.resize(32, 24);
        assert!(matches!(
            publish(&decoded),
            Ok(SessionEvent::FrameUpdated {
                width: 32,
                height: 24,
                ..
            })
        ));
        assert_eq!(
            latest_published_frame(),
            Some((32, 24, decoded.data().to_vec()))
        );

        sink.succeeds.store(false, Ordering::Relaxed);
        assert!(matches!(
            publish(&decoded),
            Ok(SessionEvent::FrameUpdated { dirty_w: 1, .. })
        ));
        drop(published);
        assert!(latest_published_frame().is_none());
    }

    #[test]
    fn retaining_direct_sink_skips_published_copy_and_recovers_on_fallback() {
        let _serial = SINK_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

        use crate::{FramePresentSink, latest_published_frame, set_global_frame_present_sink};

        struct RetainingSink {
            succeeds: AtomicBool,
            cleared: AtomicUsize,
            last: Mutex<Option<(u16, u16, Vec<u8>)>>,
        }

        impl FramePresentSink for RetainingSink {
            fn present_rgba(
                &self,
                _session_id: u64,
                width: u16,
                height: u16,
                rgba: &[u8],
                _dirty: &[DirtyRect],
            ) -> bool {
                if !self.succeeds.load(Ordering::Relaxed) {
                    return false;
                }
                *self.last.lock().unwrap() = Some((width, height, rgba.to_vec()));
                true
            }

            fn retains_latest_frame(&self) -> bool {
                true
            }

            fn latest_frame(&self) -> Option<(u16, u16, Vec<u8>)> {
                self.last.lock().unwrap().clone()
            }

            fn clear_latest_frame(&self) {
                self.cleared.fetch_add(1, Ordering::Relaxed);
                *self.last.lock().unwrap() = None;
            }
        }

        struct ResetSink;
        impl Drop for ResetSink {
            fn drop(&mut self) {
                set_global_frame_present_sink(None);
            }
        }

        let sink = Arc::new(RetainingSink {
            succeeds: AtomicBool::new(true),
            cleared: AtomicUsize::new(0),
            last: Mutex::new(None),
        });
        let _reset = ResetSink;
        set_global_frame_present_sink(Some(sink.clone()));

        let published =
            ActiveFramebuffer::new(Arc::new(RwLock::new(PublishedFramebuffer::new(4, 4))));
        let sentinel = [0xAA, 0xBB, 0xCC, 0xFF].repeat(4 * 4);
        let full = DirtyRect {
            x: 0,
            y: 0,
            w: 4,
            h: 4,
        };
        published
            .framebuffer
            .write()
            .unwrap()
            .commit_rgba_slice(4, 4, &sentinel, full);

        let decoded = Framebuffer::new(4, 4);
        let dirty = [DirtyRect {
            x: 0,
            y: 0,
            w: 1,
            h: 1,
        }];

        let (reported, direct) = published.publish(&decoded, &dirty);
        assert!(direct);
        assert_eq!(reported, Some(full));
        // Fallback buffer stays unready and keeps its sentinel pixels (copy skipped).
        assert!(!published.framebuffer.read().unwrap().is_ready());
        assert_eq!(
            &published.framebuffer.read().unwrap().data()[0..4],
            &[0xAA, 0xBB, 0xCC, 0xFF]
        );
        assert_eq!(latest_published_frame().unwrap().2[0..4], [0, 0, 0, 0]);

        // Second frame of same size produces no full-frame/resize notification.
        let (reported2, direct2) = published.publish(&decoded, &dirty);
        assert!(direct2);
        assert_eq!(reported2, None);
        assert_eq!(
            retained_frame_for(&published.framebuffer).unwrap().2[0..4],
            [0, 0, 0, 0]
        );

        // Detaching the retaining sink writes its latest frame back so software
        // fallback (forceFull pull on a static desktop) never renders black.
        set_global_frame_present_sink(None);
        assert!(published.framebuffer.read().unwrap().is_ready());
        assert_eq!(
            &published.framebuffer.read().unwrap().data()[0..4],
            &[0, 0, 0, 0]
        );
        assert_eq!(
            published.framebuffer.write().unwrap().take_dirty(true),
            Some(full)
        );

        // Re-attach, reset fallback to unready sentinel, and verify publish failure fallback.
        set_global_frame_present_sink(Some(sink.clone()));
        published.framebuffer.write().unwrap().resize(8, 8);
        published.framebuffer.write().unwrap().resize(4, 4);
        published
            .framebuffer
            .write()
            .unwrap()
            .commit_rgba_slice(4, 4, &sentinel, full);
        sink.succeeds.store(false, Ordering::Relaxed);
        let (reported_fb, direct_fb) = published.publish(&decoded, &dirty);
        assert!(!direct_fb);
        assert_eq!(reported_fb, Some(full));
        assert!(published.framebuffer.read().unwrap().is_ready());
        assert_eq!(
            &published.framebuffer.read().unwrap().data()[0..4],
            &[0, 0, 0, 0]
        );

        drop(published);
        assert_eq!(sink.cleared.load(Ordering::Relaxed), 1);
        assert!(latest_published_frame().is_none());
    }

    #[test]
    fn fastpath_sync_prescan_detects_synchronize_update_code() {
        let update = FastPathUpdatePdu {
            fragmentation: Fragmentation::Single,
            update_code: UpdateCode::Synchronize,
            compression_flags: None,
            compression_type: None,
            data: &[0x00, 0x00],
        };
        let update_bytes = encode_vec(&update).unwrap();
        let header = FastPathHeader::new(EncryptionFlags::empty(), update_bytes.len());
        let mut frame = encode_vec(&header).unwrap();
        frame.extend_from_slice(&update_bytes);

        assert!(scan_fastpath_frame_sync(&frame));
    }
}
