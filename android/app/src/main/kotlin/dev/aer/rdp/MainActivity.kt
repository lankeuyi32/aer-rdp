package dev.aer.rdp

import android.media.AudioManager
import android.os.Build
import android.os.Bundle
import android.util.Log
import android.view.Display
import android.view.Surface
import android.view.WindowManager
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import io.flutter.view.TextureRegistry
import kotlin.math.abs

// Must match `rdp_core::stats::stat::COUNT`.
private const val STAT_COUNT = 21

class MainActivity : FlutterActivity() {
    private val audioChannelName = "dev.aer.rdp/audio"
    private val nativeAudioChannelName = "dev.aer.rdp/native_audio"
    private val displayChannelName = "dev.aer.rdp/display"
    private val sessionKeepAliveChannelName = "dev.aer.rdp/session_keepalive"
    private var audioSink: AudioTrackSink? = null
    private var nativeAudioHost: NativeAudioHost? = null
    private var nativeAudioChannel: MethodChannel? = null
    private var immersiveModeEnabled = false
    private var sessionKeepAliveChannel: MethodChannel? = null
    private var videoTextureChannel: MethodChannel? = null
    private var imeChannel: MethodChannel? = null
    private var lastImeVisible: Boolean? = null
    private var videoProducer: TextureRegistry.SurfaceProducer? = null
    private val videoLibraryLoaded by lazy { loadVideoLibrary() }
    private val disconnectListener: () -> Unit = {
        sessionKeepAliveChannel?.invokeMethod("disconnectRequested", null)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        volumeControlStream = AudioManager.STREAM_MUSIC
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            window.attributes = window.attributes.apply {
                layoutInDisplayCutoutMode =
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        val sink = audioSink ?: AudioTrackSink(applicationContext).also { audioSink = it }
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        val audioTaskQueue = messenger.makeBackgroundTaskQueue()

        MethodChannel(messenger, audioChannelName, StandardMethodCodec.INSTANCE, audioTaskQueue)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "open" -> {
                        val sampleRate = call.argument<Int>("sampleRate") ?: 48000
                        val channels = call.argument<Int>("channels") ?: 2
                        val bitsPerSample = call.argument<Int>("bitsPerSample") ?: 16
                        result.success(sink.open(sampleRate, channels, bitsPerSample))
                    }
                    "writePcm" -> {
                        val pcm = call.argument<ByteArray>("pcmBytes") ?: ByteArray(0)
                        result.success(sink.writePcm(pcm))
                    }
                    "pollPlayoutDelta" -> {
                        result.success(sink.pollPlayoutDelta())
                    }
                    "pause" -> {
                        sink.pause()
                        result.success(null)
                    }
                    "resume" -> {
                        sink.resume()
                        result.success(null)
                    }
                    "close" -> {
                        sink.close()
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }

        val nativeHost = nativeAudioHost ?: NativeAudioHost(
            context = applicationContext,
            onStart = { sampleRate, channels, bitsPerSample ->
                if (!videoLibraryLoaded) {
                    false
                } else {
                    try {
                        nativeStartAudio(sampleRate, channels, bitsPerSample)
                    } catch (error: UnsatisfiedLinkError) {
                        Log.w("AerRdp", "Native audio start unavailable", error)
                        false
                    }
                }
            },
            onPause = {
                if (videoLibraryLoaded) {
                    try {
                        nativePauseAudio()
                    } catch (error: UnsatisfiedLinkError) {
                        Log.w("AerRdp", "Native audio pause unavailable", error)
                    }
                }
            },
            onResume = {
                if (videoLibraryLoaded) {
                    try {
                        nativeResumeAudio()
                    } catch (error: UnsatisfiedLinkError) {
                        Log.w("AerRdp", "Native audio resume unavailable", error)
                    }
                }
            },
            onDuckGain = { gain ->
                if (videoLibraryLoaded) {
                    try {
                        nativeSetAudioDuckGain(gain)
                    } catch (error: UnsatisfiedLinkError) {
                        Log.w("AerRdp", "Native audio duck gain unavailable", error)
                    }
                }
            },
            onStop = {
                if (videoLibraryLoaded) {
                    try {
                        nativeStopAudio()
                    } catch (error: UnsatisfiedLinkError) {
                        Log.w("AerRdp", "Native audio stop unavailable", error)
                    }
                }
            },
        ).also { nativeAudioHost = it }

        nativeAudioChannel = MethodChannel(
            messenger,
            nativeAudioChannelName,
            StandardMethodCodec.INSTANCE,
            audioTaskQueue,
        ).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "start" -> {
                        val sampleRate = call.argument<Int>("sampleRate") ?: 48000
                        val channels = call.argument<Int>("channels") ?: 2
                        val bitsPerSample = call.argument<Int>("bitsPerSample") ?: 16
                        result.success(nativeHost.start(sampleRate, channels, bitsPerSample))
                    }
                    "pause" -> {
                        nativeHost.pause()
                        result.success(null)
                    }
                    "resume" -> {
                        nativeHost.resume()
                        result.success(null)
                    }
                    "stop" -> {
                        nativeHost.stop()
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, displayChannelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "setImmersiveMode" -> {
                        val enabled = call.argument<Boolean>("enabled")
                        if (enabled == null) {
                            result.error("invalid_arguments", "enabled is required", null)
                        } else {
                            immersiveModeEnabled = enabled
                            applyImmersiveMode()
                            result.success(null)
                        }
                    }
                    "setPreferredFrameRate" -> {
                        val fps = (call.argument<Number>("fps")?.toFloat() ?: 0f)
                        applyPreferredFrameRate(fps)
                        result.success(null)
                    }
                    "log" -> {
                        val msg = call.argument<String>("message") ?: ""
                        if (msg.isNotEmpty()) {
                            Log.i("AerRdp", msg)
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }

        sessionKeepAliveChannel = MethodChannel(messenger, sessionKeepAliveChannelName).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "start" -> {
                        try {
                            RdpSessionService.start(
                                applicationContext,
                                call.argument<String>("title"),
                                call.argument<String>("subtitle"),
                            )
                            result.success(null)
                        } catch (error: IllegalStateException) {
                            result.error("keep_alive_start_failed", error.message, null)
                        } catch (error: SecurityException) {
                            result.error("keep_alive_start_failed", error.message, null)
                        }
                    }
                    "stop" -> {
                        RdpSessionService.stop()
                        result.success(null)
                    }
                    "takeDisconnectRequest" -> result.success(RdpSessionService.takeDisconnectRequest())
                    else -> result.notImplemented()
                }
            }
        }
        RdpSessionService.onDisconnectRequested = disconnectListener

        imeChannel = MethodChannel(messenger, "dev.aer.rdp/ime").apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "isImeVisible" -> result.success(currentImeVisible())
                    else -> result.notImplemented()
                }
            }
        }
        MethodChannel(messenger, "dev.aer.rdp/stats").setMethodCallHandler { call, result ->
            when (call.method) {
                "read" -> result.success(readStats())
                else -> result.notImplemented()
            }
        }

        // Floating and split IMEs report no bottom inset, so track visibility directly.
        ViewCompat.setOnApplyWindowInsetsListener(window.decorView) { view, insets ->
            val visible = insets.isVisible(WindowInsetsCompat.Type.ime())
            if (visible != lastImeVisible) {
                lastImeVisible = visible
                imeChannel?.invokeMethod("imeVisibilityChanged", visible)
            }
            ViewCompat.onApplyWindowInsets(view, insets)
        }

        videoTextureChannel = MethodChannel(messenger, "dev.aer.rdp/video_texture").apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "createTexture" -> {
                        disposeVideoTexture()
                        val width = call.argument<Int>("width") ?: 0
                        val height = call.argument<Int>("height") ?: 0
                        result.success(createVideoTexture(flutterEngine, width, height))
                    }
                    "resizeTexture" -> {
                        val textureId = call.argument<Number>("textureId")?.toLong()
                        val width = call.argument<Int>("width") ?: 0
                        val height = call.argument<Int>("height") ?: 0
                        val producer = videoProducer
                        val resized = if (
                            producer != null && producer.id() == textureId && width > 0 && height > 0
                        ) {
                            try {
                                producer.setSize(width, height)
                                attachVideoSurface(producer)
                            } catch (error: RuntimeException) {
                                Log.w("AerRdp", "Could not resize RDP video texture", error)
                                false
                            }
                        } else {
                            false
                        }
                        result.success(resized)
                    }
                    "disposeTexture" -> {
                        val textureId = call.argument<Number>("textureId")?.toLong()
                        if (textureId != null && videoProducer?.id() == textureId) {
                            disposeVideoTexture()
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        ViewCompat.setOnApplyWindowInsetsListener(window.decorView, null)
        imeChannel?.setMethodCallHandler(null)
        imeChannel = null
        lastImeVisible = null
        nativeAudioChannel?.setMethodCallHandler(null)
        nativeAudioChannel = null
        nativeAudioHost?.stop()
        videoTextureChannel?.setMethodCallHandler(null)
        videoTextureChannel = null
        disposeVideoTexture()
        sessionKeepAliveChannel?.setMethodCallHandler(null)
        sessionKeepAliveChannel = null
        if (RdpSessionService.onDisconnectRequested === disconnectListener) {
            RdpSessionService.onDisconnectRequested = null
        }
        super.cleanUpFlutterEngine(flutterEngine)
    }

    private fun currentImeVisible(): Boolean =
        ViewCompat.getRootWindowInsets(window.decorView)
            ?.isVisible(WindowInsetsCompat.Type.ime()) ?: false

    private fun readStats(): List<Long>? {
        if (!videoLibraryLoaded) return null
        return try {
            List(STAT_COUNT) { nativeReadStat(it) }
        } catch (error: UnsatisfiedLinkError) {
            Log.w("AerRdp", "RDP stats unavailable", error)
            null
        }
    }

    private external fun nativeReadStat(id: Int): Long

    private external fun nativeAttachSurface(surface: Surface, width: Int, height: Int): Boolean
    private external fun nativeDetachSurface()

    private external fun nativeStartAudio(sampleRate: Int, channels: Int, bitsPerSample: Int): Boolean
    private external fun nativePauseAudio()
    private external fun nativeResumeAudio()
    private external fun nativeSetAudioDuckGain(gain: Float)
    private external fun nativeStopAudio()

    private fun loadVideoLibrary(): Boolean {
        return try {
            System.loadLibrary("rdp_ffi")
            true
        } catch (error: UnsatisfiedLinkError) {
            Log.w("AerRdp", "RDP video library unavailable", error)
            false
        }
    }

    private fun createVideoTexture(flutterEngine: FlutterEngine, width: Int, height: Int): Long? {
        if (width <= 0 || height <= 0 || !videoLibraryLoaded) return null
        var attached = false
        try {
            val producer = flutterEngine.renderer.createSurfaceProducer()
            videoProducer = producer
            producer.setSize(width, height)
            producer.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
                override fun onSurfaceAvailable() {
                    if (videoProducer === producer) attachVideoSurface(producer)
                }

                override fun onSurfaceCleanup() {
                    if (videoProducer === producer) detachVideoSurface()
                }
            })
            attached = attachVideoSurface(producer)
            return if (attached) producer.id() else null
        } catch (error: RuntimeException) {
            Log.w("AerRdp", "Could not create RDP video texture", error)
            return null
        } finally {
            if (!attached) disposeVideoTexture()
        }
    }

    private fun attachVideoSurface(producer: TextureRegistry.SurfaceProducer): Boolean {
        return try {
            nativeAttachSurface(producer.surface, producer.width, producer.height)
        } catch (error: UnsatisfiedLinkError) {
            Log.w("AerRdp", "RDP video surface attachment unavailable", error)
            false
        } catch (error: RuntimeException) {
            Log.w("AerRdp", "Could not attach RDP video surface", error)
            false
        }
    }

    private fun detachVideoSurface() {
        try {
            nativeDetachSurface()
        } catch (error: UnsatisfiedLinkError) {
            Log.w("AerRdp", "RDP video surface detachment unavailable", error)
        }
    }

    private fun disposeVideoTexture() {
        val producer = videoProducer ?: return
        videoProducer = null
        detachVideoSurface()
        producer.setCallback(null)
        producer.release()
    }

    private fun applyImmersiveMode() {
        val controller = WindowCompat.getInsetsController(window, window.decorView)
        val systemBars = WindowInsetsCompat.Type.systemBars()
        if (immersiveModeEnabled) {
            controller.systemBarsBehavior =
                WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            controller.hide(systemBars)
        } else {
            controller.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_DEFAULT
            controller.show(systemBars)
        }
    }

    private fun applyPreferredFrameRate(targetFps: Float) {
        try {
            val attrs = window.attributes
            if (targetFps <= 0f) {
                attrs.preferredRefreshRate = 0f
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    attrs.preferredDisplayModeId = 0
                }
                window.attributes = attrs
                return
            }

            attrs.preferredRefreshRate = targetFps
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                val disp: Display? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    display
                } else {
                    @Suppress("DEPRECATION")
                    windowManager.defaultDisplay
                }
                val currentMode = disp?.mode
                val supported = disp?.supportedModes
                if (currentMode != null && !supported.isNullOrEmpty()) {
                    val sameRes = supported.filter {
                        it.physicalWidth == currentMode.physicalWidth &&
                            it.physicalHeight == currentMode.physicalHeight
                    }
                    val candidates = if (sameRes.isNotEmpty()) sameRes else supported.toList()
                    val best = candidates.minByOrNull { mode ->
                        val diff = mode.refreshRate - targetFps
                        if (diff >= -1.0f) abs(diff) else (1000f + abs(diff))
                    }
                    if (best != null) {
                        attrs.preferredDisplayModeId = best.modeId
                    }
                }
            }
            window.attributes = attrs
            Log.i("AerRdp", "Preferred refresh rate updated: targetFps=$targetFps modeId=${attrs.preferredDisplayModeId}")
        } catch (t: Throwable) {
            Log.w("AerRdp", "Failed to set preferred frame rate: ${t.message}")
        }
    }

    override fun onPause() {
        audioSink?.onActivityPause()
        nativeAudioHost?.onActivityPause()
        super.onPause()
    }

    override fun onResume() {
        super.onResume()
        audioSink?.onActivityResume()
        nativeAudioHost?.onActivityResume()
    }

    override fun onPostResume() {
        super.onPostResume()
        if (immersiveModeEnabled) applyImmersiveMode()
    }

    override fun onDestroy() {
        disposeVideoTexture()
        nativeAudioHost?.stop()
        nativeAudioHost = null
        audioSink?.close()
        audioSink = null
        super.onDestroy()
    }
}
