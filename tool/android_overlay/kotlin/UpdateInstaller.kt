package com.parallaxnews.parallax_news

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.MessageDigest

/**
 * Installs a downloaded update through Android's PackageInstaller session API.
 *
 * On Android 12+ an app that updates ITSELF may skip the "Do you want to install
 * this update?" prompt (SessionParams.USER_ACTION_NOT_REQUIRED plus the normal
 * UPDATE_PACKAGES_WITHOUT_USER_ACTION permission). If Android still wants the
 * user to confirm (older Android, or its rules aren't met) it reports
 * STATUS_PENDING_USER_ACTION and we show its one-tap prompt, as before.
 *
 * Channel "parallax/installer":
 *   install(path, sha256) -> null once the session is committed (the app is then
 *                            closed and replaced by Android), or an error.
 *   Calls back "result" {status, message} if the install fails afterwards.
 */
object UpdateInstaller {
    private const val CHANNEL = "parallax/installer"
    private val main = Handler(Looper.getMainLooper())
    internal var channel: MethodChannel? = null

    fun register(context: Context, engine: FlutterEngine) {
        val app = context.applicationContext
        channel = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL).also {
            it.setMethodCallHandler { call, result ->
                when (call.method) {
                    "install" -> {
                        val path = call.argument<String>("path")
                        val sha = call.argument<String>("sha256")
                        if (path == null || sha == null) {
                            result.error("args", "path and sha256 are required", null)
                            return@setMethodCallHandler
                        }
                        // Hashing and copying ~40 MB: keep it off the UI thread.
                        Thread {
                            try {
                                install(app, File(path), sha)
                                main.post { result.success(null) }
                            } catch (e: Throwable) {
                                main.post { result.error("failed", e.message ?: e.javaClass.simpleName, null) }
                            }
                        }.start()
                    }
                    "silentSupported" -> result.success(Build.VERSION.SDK_INT >= 31)
                    else -> result.notImplemented()
                }
            }
        }
    }

    private fun install(context: Context, apk: File, sha256: String) {
        require(apk.isFile) { "update file missing" }
        val digest = MessageDigest.getInstance("SHA-256")
        apk.inputStream().use { input ->
            val buf = ByteArray(1 shl 16)
            while (true) {
                val n = input.read(buf)
                if (n < 0) break
                digest.update(buf, 0, n)
            }
        }
        val actual = digest.digest().joinToString("") { "%02x".format(it) }
        require(actual.equals(sha256, ignoreCase = true)) { "checksum mismatch; the download was not installed" }

        val installer = context.packageManager.packageInstaller
        val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL)
        params.setAppPackageName(context.packageName)
        params.setSize(apk.length())
        if (Build.VERSION.SDK_INT >= 31) {
            params.setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED)
        }
        val id = installer.createSession(params)
        val session = installer.openSession(id)
        try {
            session.openWrite("base.apk", 0, apk.length()).use { out ->
                apk.inputStream().use { it.copyTo(out, 1 shl 16) }
                session.fsync(out)
            }
            val intent = Intent(context, InstallReceiver::class.java).setPackage(context.packageName)
            val flags = PendingIntent.FLAG_UPDATE_CURRENT or
                (if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0)
            val pending = PendingIntent.getBroadcast(context, id, intent, flags)
            session.commit(pending.intentSender)
        } catch (e: Throwable) {
            session.abandon()
            throw e
        } finally {
            session.close()
        }
    }

    internal fun report(status: Int, message: String?) {
        main.post { channel?.invokeMethod("result", mapOf("status" to status, "message" to (message ?: ""))) }
    }
}

/** Receives the install session's outcome from Android. */
class InstallReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)
        when (status) {
            PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                // Android wants the user to confirm: show its install prompt.
                val confirm: Intent? = if (Build.VERSION.SDK_INT >= 33) {
                    intent.getParcelableExtra(Intent.EXTRA_INTENT, Intent::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    intent.getParcelableExtra(Intent.EXTRA_INTENT)
                }
                if (confirm != null) {
                    confirm.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    try {
                        context.startActivity(confirm)
                    } catch (e: Throwable) {
                        UpdateInstaller.report(status, e.message)
                    }
                }
                UpdateInstaller.report(status, "confirm")
            }
            PackageInstaller.STATUS_SUCCESS -> UpdateInstaller.report(status, null)
            else -> UpdateInstaller.report(status, intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE))
        }
    }
}
