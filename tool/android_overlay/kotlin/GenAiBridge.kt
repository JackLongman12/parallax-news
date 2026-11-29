package com.parallaxnews.parallax_news

import android.content.Context
import android.os.Handler
import android.os.Looper
import com.google.common.util.concurrent.ListenableFuture
import com.google.mlkit.genai.common.DownloadCallback
import com.google.mlkit.genai.common.FeatureStatus
import com.google.mlkit.genai.common.GenAiException
import com.google.mlkit.genai.prompt.Generation
import com.google.mlkit.genai.prompt.TextPart
import com.google.mlkit.genai.prompt.generateContentRequest
import com.google.mlkit.genai.prompt.java.GenerativeModelFutures
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executor

/**
 * On-device summaries with Gemini Nano through Android AICore, using the
 * ML Kit GenAI Prompt API (Google's current API for Nano; it supports newer
 * phones such as the Galaxy S26 series). Nothing leaves the phone.
 *
 * Channel "parallax/genai":
 *   status()              -> "available" | "downloadable" | "downloading" | "unavailable:<reason>"
 *   summarize(text, n)    -> String (n = 1..3 bullets, one per line)
 */
object GenAiBridge {
    private const val CHANNEL = "parallax/genai"
    private const val MAX_CHARS = 8000 // input; leaves room for a long answer in the ~4000-token window
    private const val MAX_OUT = 700 // tokens: an overview plus 5-7 detailed bullets
    private val main = Handler(Looper.getMainLooper())
    private val onMain = Executor { r -> main.post(r) }
    private var model: GenerativeModelFutures? = null

    private fun model(): GenerativeModelFutures =
        model ?: GenerativeModelFutures.from(Generation.getClient()).also { model = it }

    @Suppress("UNUSED_PARAMETER")
    fun register(context: Context, engine: FlutterEngine) {
        MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "status" -> {
                    val m = try {
                        model()
                    } catch (e: Throwable) {
                        result.success("unavailable:${reason(e)} ${device()}")
                        return@setMethodCallHandler
                    }
                    whenDone(m.checkStatus(), { code ->
                        if (code == FeatureStatus.UNAVAILABLE) probe(m, result) else result.success(name(code))
                    }, { e ->
                        result.success("unavailable:${reason(e)} ${device()}")
                    })
                }
                "summarize" -> {
                    val text = (call.argument<String>("text") ?: "").take(MAX_CHARS)
                    val prompt = call.argument<String>("prompt")
                        ?: "Summarize the news coverage below in detail, in 5 to 7 bullet points starting with \"- \". " +
                        "Use only facts stated in the text.\n\nCoverage:\n"
                    summarize(prompt + text, result)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun summarize(prompt: String, result: MethodChannel.Result) {
        val m = try {
            model()
        } catch (e: Throwable) {
            result.error("unavailable", reason(e), null)
            return
        }
        whenDone(m.checkStatus(), { code ->
            when (code) {
                FeatureStatus.AVAILABLE -> generate(m, prompt, result)
                FeatureStatus.DOWNLOADABLE -> m.download(object : DownloadCallback {
                    override fun onDownloadCompleted() {
                        main.post { generate(m, prompt, result) }
                    }
                    override fun onDownloadFailed(e: GenAiException) {
                        main.post { result.error("unavailable", reason(e), null) }
                    }
                    override fun onDownloadProgress(bytes: Long) {}
                    override fun onDownloadStarted(bytes: Long) {}
                })
                FeatureStatus.DOWNLOADING -> result.error("downloading", "The model is still downloading.", null)
                // AICore sometimes reports UNAVAILABLE before its config has synced; try anyway,
                // the real AICore error (with its code) comes back if it truly can't run.
                else -> generate(m, prompt, result)
            }
        }, { e -> result.error("unavailable", reason(e), null) })
    }

    private fun generate(m: GenerativeModelFutures, prompt: String, result: MethodChannel.Result) {
        val request = try {
            generateContentRequest(TextPart(prompt)) {
                temperature = 0f // most literal, least inventive
                topK = 1
                maxOutputTokens = MAX_OUT
            }
        } catch (e: Throwable) {
            result.error("failed", reason(e), null)
            return
        }
        whenDone(m.generateContent(request), { r ->
            val out = r.candidates.firstOrNull()?.text
            if (out.isNullOrBlank()) result.error("failed", "The model returned no text.", null) else result.success(out)
        }, { e -> result.error("failed", reason(e), null) })
    }

    /**
     * checkStatus() said UNAVAILABLE. Ask the model for one word: if it answers, Nano works
     * and the status was stale; if not, report AICore's own error message and code.
     */
    private fun probe(m: GenerativeModelFutures, result: MethodChannel.Result) {
        val request = try {
            generateContentRequest(TextPart("Reply with the single word: ok")) { temperature = 0f }
        } catch (e: Throwable) {
            result.success("unavailable:${reason(e)} ${device()}")
            return
        }
        whenDone(m.generateContent(request), { _ -> result.success("available") }, { e ->
            result.success("unavailable:${reason(e)} ${device()}")
        })
    }

    private fun device(): String =
        "[${android.os.Build.MANUFACTURER} ${android.os.Build.MODEL}, Android ${android.os.Build.VERSION.SDK_INT}]"

    /** Runs [onOk]/[onErr] on the main thread once the future completes. */
    private fun <T> whenDone(future: ListenableFuture<T>, onOk: (T) -> Unit, onErr: (Throwable) -> Unit) {
        future.addListener({
            try {
                onOk(future.get())
            } catch (e: Exception) {
                onErr(e.cause ?: e)
            }
        }, onMain)
    }

    /** The error's message (or class), plus where it was thrown so a crash can be traced. */
    private fun reason(e: Throwable): String {
        val msg = e.message?.takeIf { it.isNotBlank() } ?: e.javaClass.simpleName
        val at = e.stackTrace.take(3).joinToString(" < ") { "${it.className.substringAfterLast('.')}.${it.methodName}:${it.lineNumber}" }
        return if (at.isEmpty()) msg else "$msg (at $at)"
    }

    private fun name(code: Int): String = when (code) {
        FeatureStatus.AVAILABLE -> "available"
        FeatureStatus.DOWNLOADABLE -> "downloadable"
        FeatureStatus.DOWNLOADING -> "downloading"
        FeatureStatus.UNAVAILABLE -> "unavailable:AICore reports Gemini Nano is not supported or not set up yet on this phone"
        else -> "unavailable:unknown AICore status $code"
    }
}
