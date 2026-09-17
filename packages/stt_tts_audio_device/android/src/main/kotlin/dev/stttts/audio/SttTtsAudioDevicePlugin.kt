package dev.stttts.audio

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.os.Handler
import android.os.Build
import android.os.HandlerThread
import android.os.Looper
import android.os.Process
import android.os.SystemClock
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.lang.ref.WeakReference
import kotlin.math.max
import kotlin.math.min

/** All device mutation is serialized on control. Only AudioRecord.read runs on
 * its dedicated capture thread. Flutter/Activity callbacks never wait for I/O. */
class SttTtsAudioDevicePlugin : FlutterPlugin, MethodChannel.MethodCallHandler,
    ActivityAware, PluginRegistry.RequestPermissionsResultListener {
    private lateinit var context: Context
    private lateinit var channel: MethodChannel
    private lateinit var controlThread: HandlerThread
    private lateinit var control: Handler
    private val main = Handler(Looper.getMainLooper())
    private var activity: ActivityPluginBinding? = null
    private var permissionResult: Reply? = null
    private var opened = false
    private var capture: Capture? = null
    private var track: AudioTrack? = null
    private var trackRate = 0
    private var activePlayback: Playback? = null
    private var focusRequest: AudioFocusRequest? = null
    private val permissionRequest = 19287

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        controlThread = HandlerThread("stt_tts_audio_control", Process.THREAD_PRIORITY_AUDIO)
        controlThread.start()
        control = Handler(controlThread.looper)
        channel = MethodChannel(binding.binaryMessenger, "stt_tts_audio_device")
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val reply = Reply(result)
        if (call.method == "open") {
            if (permissionResult != null) { reply.error("busy"); return }
            if (context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
                val host = activity?.activity
                if (host == null) { reply.error("permissionDenied"); return }
                permissionResult = reply
                host.requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), permissionRequest)
            } else {
                control.post { open(reply) }
            }
            return
        }
        control.post {
            try {
                when (call.method) {
                    "startRecording" -> startRecording(call, reply)
                    "stopRecording" -> finishRecording(reply, false)
                    "cancelRecording" -> finishRecording(reply, true)
                    "play" -> play(call, reply)
                    "stop" -> { stopPlayback(null); reply.success(null) }
                    "dispose" -> disposeDevice(reply)
                    else -> reply.notImplemented()
                }
            } catch (_: SecurityException) {
                reply.error("permissionDenied")
            } catch (_: Throwable) {
                reply.error(if (call.method == "dispose") "cleanupFailed" else "deviceUnavailable")
            }
        }
    }

    private fun open(reply: Reply) {
        if (opened) { reply.error("busy"); return }
        try {
            val manager = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            val request = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
                .setAudioAttributes(attributes())
                .setOnAudioFocusChangeListener({ change ->
                    if (change < 0) {
                        stopPlayback("playbackFailed")
                        capture?.let {
                            it.failure = true
                            it.running.set(false)
                            try { it.recorder.stop() } catch (_: Throwable) { }
                        }
                    }
                }, control)
                .build()
            if (manager.requestAudioFocus(request) != AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
                reply.error("deviceUnavailable"); return
            }
            focusRequest = request
            opened = true
            reply.success(mapOf("captureSampleRate" to 16000, "maxPlaybackSamples" to 192000))
        } catch (_: Throwable) { reply.error("deviceUnavailable") }
    }

    private fun startRecording(call: MethodCall, reply: Reply) {
        if (!opened) { reply.error("closed"); return }
        if (capture != null || activePlayback != null) { reply.error("busy"); return }
        val maximum = call.argument<Int>("maxSamples") ?: 0
        if (maximum !in 1..480000) { reply.error("invalidArgument"); return }
        val minimum = AudioRecord.getMinBufferSize(16000, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        if (minimum <= 0) { reply.error("deviceUnavailable"); return }
        val recorder = AudioRecord.Builder()
            .setAudioSource(MediaRecorder.AudioSource.VOICE_RECOGNITION)
            .setAudioFormat(AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setSampleRate(16000).setChannelMask(AudioFormat.CHANNEL_IN_MONO).build())
            .setBufferSizeInBytes(max(minimum, 4096)).build()
        if (recorder.state != AudioRecord.STATE_INITIALIZED) {
            recorder.release(); reply.error("deviceUnavailable"); return
        }
        val session = try { Capture(recorder, maximum) } catch (failure: Throwable) {
            recorder.release()
            throw failure
        }
        try {
            recorder.startRecording()
            if (recorder.recordingState != AudioRecord.RECORDSTATE_RECORDING) {
                recorder.release(); reply.error("captureFailed"); return
            }
        } catch (_: Throwable) {
            recorder.release(); reply.error("captureFailed"); return
        }
        capture = session
        val weakCapture = WeakReference(session)
        session.deadline = Runnable {
            val current = weakCapture.get()
            if (current != null && capture === current && current.running.getAndSet(false)) {
                try { current.recorder.stop() } catch (_: Throwable) { }
            }
        }
        control.postDelayed(session.deadline!!, max(1L, maximum * 1000L / 16000))
        val worker = Thread({
            Process.setThreadPriority(Process.THREAD_PRIORITY_AUDIO)
            val input = ShortArray(1024)
            try {
                while (session.running.get() && session.count < maximum) {
                    val count = recorder.read(input, 0, min(input.size, maximum - session.count), AudioRecord.READ_BLOCKING)
                    if (count < 0) {
                        if (session.running.get()) session.failure = true
                        break
                    }
                    if (count == 0) continue
                    for (i in 0 until count) session.samples[session.count++] = input[i] / 32768.0f
                }
            } catch (_: Throwable) {
                if (session.running.get()) session.failure = true
            } finally {
                session.running.set(false)
                try { recorder.stop() } catch (_: Throwable) { }
                try { recorder.release() } catch (_: Throwable) { session.failure = true }
                session.deadline?.let { control.removeCallbacks(it) }
                session.done.complete(Unit)
            }
        }, "stt_tts_capture").apply { isDaemon = true }
        try { worker.start() } catch (failure: Throwable) {
            session.running.set(false)
            session.deadline?.let { control.removeCallbacks(it) }
            try { recorder.stop() } catch (_: Throwable) { }
            recorder.release()
            session.done.complete(Unit)
            capture = null
            throw failure
        }
        reply.success(null)
    }

    private fun finishRecording(reply: Reply, discard: Boolean) {
        val session = capture
        if (session == null) {
            if (discard) reply.success(null) else reply.error("busy")
            return
        }
        session.running.set(false)
        if (!session.done.isDone) try { session.recorder.stop() } catch (_: Throwable) { }
        try {
            session.done.get(2, TimeUnit.SECONDS)
        } catch (_: Throwable) {
            // Retain the owner if the native read has not returned. No release
            // is raced against an active read and no new recording can start.
            reply.error("cleanupFailed"); return
        }
        capture = null
        session.deadline?.let { control.removeCallbacks(it) }
        if (discard) reply.success(null)
        else if (session.failure) reply.error("captureFailed")
        else reply.success(session.samples.copyOf(session.count))
    }

    private fun attributes() = AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_MEDIA)
        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build()

    private fun play(call: MethodCall, reply: Reply) {
        if (!opened) { reply.error("closed"); return }
        if (activePlayback != null || capture != null) { reply.error("busy"); return }
        val rate = call.argument<Int>("sampleRate") ?: 0
        val samples = call.argument<FloatArray>("samples")
        val id = call.argument<Number>("requestId")?.toLong() ?: -1
        if (rate !in 8000..192000 || samples == null || samples.isEmpty() ||
            samples.size > min(rate, 192000) || id < 0 || samples.any { !it.isFinite() || kotlin.math.abs(it) > 1 }) {
            reply.error("invalidArgument"); return
        }
        if (track == null || trackRate != rate) {
            track?.release()
            track = null
            val minimum = AudioTrack.getMinBufferSize(rate, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_FLOAT)
            if (minimum <= 0) { reply.error("deviceUnavailable"); return }
            val created = AudioTrack.Builder().setAudioAttributes(attributes())
                .setAudioFormat(AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_FLOAT)
                    .setSampleRate(rate).setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build())
                .setBufferSizeInBytes(max(minimum, rate / 100 * 4))
                .setTransferMode(AudioTrack.MODE_STREAM)
                .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY).build()
            if (created.state != AudioTrack.STATE_INITIALIZED) {
                created.release(); reply.error("deviceUnavailable"); return
            }
            track = created
            trackRate = rate
        }
        val sink = track!!
        // Before API 31 a short final chunk may never start until the driver's
        // startup threshold is filled. Use the smallest supported threshold on
        // modern Android; otherwise append a bounded silent tail, and include
        // that tail in the consumption acknowledgement instead of timing out.
        val threshold = if (Build.VERSION.SDK_INT >= 31) sink.setStartThresholdInFrames(1)
            else sink.bufferSizeInFrames
        if (threshold !in 1..rate) { reply.error("deviceUnavailable"); return }
        val queued = if (samples.size < threshold) samples.copyOf(threshold) else samples
        val playback = Playback(id, queued, reply,
            sink.playbackHeadPosition.toLong() and 0xffffffffL,
            SystemClock.uptimeMillis() + 3000L + queued.size * 1000L / rate)
        activePlayback = playback
        try { sink.play() } catch (_: Throwable) {
            stopPlayback("playbackFailed"); return
        }
        pump(playback)
    }

    private fun pump(playback: Playback) {
        if (activePlayback !== playback) return
        val sink = track ?: run { stopPlayback("playbackFailed"); return }
        try {
            if (playback.offset < playback.samples.size) {
                val written = sink.write(playback.samples, playback.offset,
                    playback.samples.size - playback.offset, AudioTrack.WRITE_NON_BLOCKING)
                if (written < 0) { stopPlayback("playbackFailed"); return }
                playback.offset += written
            }
            val head = sink.playbackHeadPosition.toLong() and 0xffffffffL
            val consumed = (head - playback.startFrame) and 0xffffffffL
            if (playback.offset == playback.samples.size && consumed >= playback.samples.size) {
                activePlayback = null
                playback.reply.success(null)
            } else if (SystemClock.uptimeMillis() > playback.deadline) {
                stopPlayback("playbackFailed")
            } else {
                control.postDelayed({ pump(playback) }, 5)
            }
        } catch (_: Throwable) { stopPlayback("playbackFailed") }
    }

    private fun stopPlayback(error: String?) {
        val pending = activePlayback
        activePlayback = null // Fence every already queued poll first.
        var failure = error
        try {
            track?.pause()
            track?.flush()
        } catch (_: Throwable) { failure = "playbackFailed" }
        if (failure == null) pending?.reply?.success(null) else pending?.reply?.error(failure)
        if (failure != null && error == null) throw IllegalStateException("Playback flush failed")
    }

    private fun disposeDevice(reply: Reply?) {
        var failed = false
        try { stopPlayback(null) } catch (_: Throwable) { failed = true }
        val session = capture
        if (session != null) {
            session.running.set(false)
            if (!session.done.isDone) try { session.recorder.stop() } catch (_: Throwable) { }
            try { session.done.get(2, TimeUnit.SECONDS); capture = null }
            catch (_: Throwable) { failed = true }
        }
        try { track?.release(); track = null } catch (_: Throwable) { failed = true }
        focusRequest?.let {
            try {
                val manager = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
                manager.abandonAudioFocusRequest(it)
            } catch (_: Throwable) { failed = true }
        }
        focusRequest = null
        opened = false
        if (failed) reply?.error("cleanupFailed") else reply?.success(null)
    }

    private inner class Reply(private val result: MethodChannel.Result) {
        private val completed = AtomicBoolean(false)
        fun success(value: Any?) { if (completed.compareAndSet(false, true)) main.post { result.success(value) } }
        fun error(code: String) { if (completed.compareAndSet(false, true)) main.post { result.error(code, "Native audio operation failed.", null) } }
        fun notImplemented() { if (completed.compareAndSet(false, true)) main.post { result.notImplemented() } }
    }

    private class Capture(val recorder: AudioRecord, maximum: Int) {
        val running = AtomicBoolean(true)
        val samples = FloatArray(maximum)
        val done = CompletableFuture<Unit>()
        var count = 0
        @Volatile var failure = false
        var deadline: Runnable? = null
    }

    private inner class Playback(val id: Long, val samples: FloatArray, val reply: Reply,
        val startFrame: Long, val deadline: Long) { var offset = 0 }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray): Boolean {
        if (requestCode != permissionRequest) return false
        val reply = permissionResult ?: return true
        permissionResult = null
        if (grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED)
            control.post { open(reply) }
        else reply.error("permissionDenied")
        return true
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding
        binding.addRequestPermissionsResultListener(this)
    }
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = onAttachedToActivity(binding)
    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()
    override fun onDetachedFromActivity() {
        activity?.removeRequestPermissionsResultListener(this)
        activity = null
        permissionResult?.error("permissionDenied")
        permissionResult = null
    }
    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        onDetachedFromActivity()
        control.post { try { disposeDevice(null) } finally { controlThread.quitSafely() } }
    }
}
