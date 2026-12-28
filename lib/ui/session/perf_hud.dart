import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../services/session_stats_service.dart';

/// Once-per-second overlay of native decode and presentation counters.
class PerfHud extends StatefulWidget {
  const PerfHud({
    super.key,
    required this.remoteWidth,
    required this.remoteHeight,
  });

  final int remoteWidth;
  final int remoteHeight;

  @override
  State<PerfHud> createState() => _PerfHudState();
}

class _PerfHudState extends State<PerfHud> {
  final Stopwatch _clock = Stopwatch()..start();
  Timer? _timer;
  SessionStatsSample? _previous;
  List<String> _lines = const ['正在采集…'];

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _poll());
    unawaited(_poll());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _poll() async {
    final values = await SessionStatsService.read();
    if (!mounted) return;
    if (values == null) {
      setState(() => _lines = const ['性能数据不可用']);
      return;
    }
    final sample = SessionStatsSample(values, _clock.elapsed);
    final previous = _previous;
    _previous = sample;
    if (previous == null) return;
    final seconds = (sample.at - previous.at).inMicroseconds / 1e6;
    if (seconds <= 0) return;

    int delta(int index) => math.max(0, sample[index] - previous[index]);
    String rate(int index) => (delta(index) / seconds).toStringAsFixed(0);
    String ms(num micros) => (micros / 1000).toStringAsFixed(1);
    String average(int totalIndex, int countIndex) {
      final count = delta(countIndex);
      return count == 0 ? '-' : ms(delta(totalIndex) / count);
    }

    final mbps = delta(SessionStatsSample.bytesReceived) * 8 / seconds / 1e6;
    final legacyMbps =
        delta(SessionStatsSample.fastPathBytes) * 8 / seconds / 1e6;
    final version = sample[SessionStatsSample.egfxVersion];
    final graphics = version == 0
        ? '未启用 EGFX'
        : 'RDP ${version ~/ 10}.${version % 10}';
    final h264Tag = _formatH264Backend(sample);
    final h264Prefix = h264Tag == null ? 'H.264' : 'H.264 $h264Tag ·';
    final audioTag = _formatAudioBackend(
      sample[SessionStatsSample.audioBackend],
    );
    final audioSuffix = audioTag == null ? '' : ' · 音频 $audioTag';
    setState(() {
      _lines = [
        '桌面 ${widget.remoteWidth}×${widget.remoteHeight}',
        '收帧 ${rate(SessionStatsSample.framesPublished)} fps · '
            '显示 ${rate(SessionStatsSample.framesPresented)} fps',
        '丢帧 ${rate(SessionStatsSample.framesDropped)}/s · '
            '码率 ${mbps.toStringAsFixed(1)} Mbps',
        '解码 平均 ${average(SessionStatsSample.pduProcessUsTotal, SessionStatsSample.pdus)}'
            ' · 最大 ${ms(sample[SessionStatsSample.pduProcessUsMax])} ms',
        '$h264Prefix 平均 ${average(SessionStatsSample.h264UsTotal, SessionStatsSample.h264Decodes)}'
            ' · 最大 ${ms(sample[SessionStatsSample.h264UsMax])} ms'
            ' · ${rate(SessionStatsSample.h264Decodes)}/s',
        '图形 $graphics · 帧 ${rate(SessionStatsSample.egfxFrames)}/s'
            ' · 旧通道 ${legacyMbps.toStringAsFixed(1)} Mbps',
        '编码/s AVC420 ${rate(SessionStatsSample.updatesAvc420)}'
            ' · AVC444 ${rate(SessionStatsSample.updatesAvc444)}'
            ' · Clear ${rate(SessionStatsSample.updatesClearCodec)}',
        '　　　 Planar ${rate(SessionStatsSample.updatesPlanar)}'
            ' · RFX ${rate(SessionStatsSample.updatesRemoteFx)}'
            ' · 渐进 ${rate(SessionStatsSample.updatesProgressive)}',
        '呈现 平均 ${average(SessionStatsSample.presentUsTotal, SessionStatsSample.framesPresented)}'
            ' · 最大 ${ms(sample[SessionStatsSample.presentUsMax])} ms$audioSuffix',
      ];
    });
  }

  static String? _formatH264Backend(SessionStatsSample sample) {
    final backend = sample[SessionStatsSample.h264Backend];
    final reason = _formatH264FallbackReason(
      sample[SessionStatsSample.h264FallbackReason],
      sample[SessionStatsSample.h264Detail],
    );
    return switch (backend) {
      H264Backend.hardware => '硬解',
      H264Backend.platformSoftware =>
        reason != null ? '系统软解($reason)' : '系统软解',
      H264Backend.bundledSoftware =>
        reason != null ? '软解($reason)' : '软解(OpenH264)',
      _ => null,
    };
  }

  static String? _formatH264FallbackReason(int reason, int detail) {
    String hexDetail() => '0x${detail.toUnsigned(64).toRadixString(16)}';
    return switch (reason) {
      H264FallbackReason.none => null,
      H264FallbackReason.libMissing => '无libmediandk',
      H264FallbackReason.createFailed => '创建失败',
      H264FallbackReason.configureFailed =>
        detail != 0 ? '配置失败 ${hexDetail()}' : '配置失败',
      H264FallbackReason.unsupportedColorFormat => '格式 ${hexDetail()}',
      H264FallbackReason.outputTimeout => '超时',
      H264FallbackReason.codecError => detail != 0 ? '错误 ${hexDetail()}' : '错误',
      H264FallbackReason.spsParseFailed => 'SPS解析失败',
      H264FallbackReason.platformSwCodec => '仅软解组件',
      _ => '原因$reason',
    };
  }

  static String? _formatAudioBackend(int backend) {
    return switch (backend) {
      AudioBackend.aaudio => 'AAudio',
      AudioBackend.audioTrack => 'AudioTrack',
      _ => null,
    };
  }

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        decoration: BoxDecoration(
          color: const Color(0xB3000000),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(
          _lines.join('\n'),
          style: const TextStyle(
            color: Colors.white,
            fontSize: 11,
            height: 1.35,
            fontFamily: 'monospace',
          ),
        ),
      ),
    );
  }
}
