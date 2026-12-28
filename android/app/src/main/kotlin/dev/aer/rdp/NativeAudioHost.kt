package dev.aer.rdp

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Build
import android.util.Log

class NativeAudioHost(
    context: Context,
    private val onStart: (Int, Int, Int) -> Boolean,
    private val onPause: () -> Unit,
    private val onResume: () -> Unit,
    private val onDuckGain: (Float) -> Unit,
    private val onStop: () -> Unit,
) {
    private val audioManager: AudioManager? =
        context.getSystemService(Context.AUDIO_SERVICE) as? AudioManager

    private var focusRequest: AudioFocusRequest? = null
    private var hasAudioFocus: Boolean = false
    private var isStarted: Boolean = false
    private var isExplicitlyPaused: Boolean = false
    private var isActivityPaused: Boolean = false
    private var isFocusLost: Boolean = false

    private val focusListener = AudioManager.OnAudioFocusChangeListener { focusChange ->
        synchronized(this@NativeAudioHost) {
            when (focusChange) {
                AudioManager.AUDIOFOCUS_GAIN -> {
                    isFocusLost = false
                    hasAudioFocus = true
                    if (isStarted) {
                        onDuckGain(1.0f)
                        if (!isExplicitlyPaused && !isActivityPaused) {
                            onResume()
                        }
                    }
                }
                AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> {
                    if (isStarted) {
                        onDuckGain(0.2f)
                    }
                }
                AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> {
                    isFocusLost = true
                    if (isStarted) {
                        onPause()
                    }
                }
                AudioManager.AUDIOFOCUS_LOSS -> {
                    isFocusLost = true
                    hasAudioFocus = false
                    if (isStarted) {
                        onPause()
                    }
                }
            }
        }
    }

    @Synchronized
    fun start(sampleRate: Int, channels: Int, bitsPerSample: Int): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            return false
        }

        stop()

        if (sampleRate <= 0 || channels !in 1..2 || bitsPerSample != 16) {
            return false
        }

        val focusResult = requestFocusApi26()

        val started = try {
            onStart(sampleRate, channels, bitsPerSample)
        } catch (t: Throwable) {
            Log.w("AerRdp", "NativeAudioHost.onStart threw: ${t.message}")
            false
        }
        if (!started) {
            abandonFocusApi26()
            return false
        }

        isStarted = true
        isExplicitlyPaused = false
        isFocusLost = (focusResult == AudioManager.AUDIOFOCUS_REQUEST_DELAYED)
        onDuckGain(1.0f)
        if (isActivityPaused || isFocusLost) {
            onPause()
        }
        Log.i(
            "AerRdp",
            "NativeAudioHost.start ok: rate=$sampleRate ch=$channels bits=$bitsPerSample focus=$hasAudioFocus delayed=$isFocusLost"
        )
        return true
    }

    @Synchronized
    fun pause() {
        isExplicitlyPaused = true
        if (isStarted) {
            onPause()
        }
    }

    @Synchronized
    fun resume() {
        isExplicitlyPaused = false
        if (!isStarted || isActivityPaused) {
            return
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !hasAudioFocus) {
            val focusResult = requestFocusApi26()
            if (focusResult == AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
                isFocusLost = false
            } else if (focusResult == AudioManager.AUDIOFOCUS_REQUEST_DELAYED) {
                isFocusLost = true
            }
        }
        if (isFocusLost) {
            return
        }
        onDuckGain(1.0f)
        onResume()
    }

    @Synchronized
    fun onActivityPause() {
        isActivityPaused = true
        if (isStarted) {
            onPause()
        }
    }

    @Synchronized
    fun onActivityResume() {
        isActivityPaused = false
        if (!isStarted || isExplicitlyPaused) {
            return
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !hasAudioFocus) {
            val focusResult = requestFocusApi26()
            if (focusResult == AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
                isFocusLost = false
            } else if (focusResult == AudioManager.AUDIOFOCUS_REQUEST_DELAYED) {
                isFocusLost = true
            }
        }
        if (isFocusLost) {
            return
        }
        onDuckGain(1.0f)
        onResume()
    }

    @Synchronized
    fun stop() {
        isExplicitlyPaused = false
        isFocusLost = false
        if (isStarted) {
            isStarted = false
            try {
                onStop()
            } catch (t: Throwable) {
                Log.w("AerRdp", "NativeAudioHost.onStop threw: ${t.message}")
            }
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            abandonFocusApi26()
        }
    }

    private fun requestFocusApi26(): Int {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            hasAudioFocus = false
            return AudioManager.AUDIOFOCUS_REQUEST_FAILED
        }
        abandonFocusApi26()
        val am = audioManager ?: return AudioManager.AUDIOFOCUS_REQUEST_FAILED
        val attributes = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
            .build()
        val req = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
            .setAudioAttributes(attributes)
            .setAcceptsDelayedFocusGain(true)
            .setOnAudioFocusChangeListener(focusListener)
            .build()
        focusRequest = req
        val res = am.requestAudioFocus(req)
        hasAudioFocus = (res == AudioManager.AUDIOFOCUS_REQUEST_GRANTED)
        return res
    }

    private fun abandonFocusApi26() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val am = audioManager ?: return
        focusRequest?.let { am.abandonAudioFocusRequest(it) }
        focusRequest = null
        hasAudioFocus = false
    }
}
