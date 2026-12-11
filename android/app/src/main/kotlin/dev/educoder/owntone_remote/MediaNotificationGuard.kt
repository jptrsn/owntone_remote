package dev.educoder.owntone_remote

import android.app.Notification
import android.app.NotificationManager
import android.content.Context
import android.service.notification.StatusBarNotification
import android.util.Log
import com.ryanheise.audioservice.AudioServiceBridge
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Issue #108 (honest-card rule), platform side.
 *
 * One job: clear the media notification while the app cannot reach the
 * server. `cancel` (Dart -> platform) is invoked when the connection leaves
 * `connected`: a card left up in that state renders transport buttons that
 * `PlayerController._action` swallows — controls that look live and are not.
 *
 * The mechanism has to be `stopForeground(STOP_FOREGROUND_REMOVE)` on the
 * AudioService instance (reached through [AudioServiceBridge]): the platform
 * REFUSES a client app's `NotificationManager.cancel()` on its own FGS
 * notification (AOSP NMS: "Don't allow client applications to cancel
 * foreground service notis"; measured silent no-op on the Pixel 6,
 * 2026-12-10). A record that is already detached (no `FOREGROUND_SERVICE`
 * flag — revoked earlier, or re-posted after the service left the
 * foreground) is not FGS-protected, so a direct cancel is sanctioned there
 * and the handler falls back to it.
 *
 * A watcher for the post-revoke detached record was designed and FALSIFIED
 * on device (2026-12-10, two incidents): the platform's own revoke
 * re-enqueues the record (flag-stripping requires a new post; postTime =
 * the revoke moment, measured 17-19 ms after `setFgsInactiveLocked` with
 * the app provably silent), so no postTime-bound rule can ever identify a
 * revoked record — and a revoked-but-connected record's controls still
 * work (session alive), so clearing it would violate the working-card
 * rule anyway. The disconnected state — the only state with genuinely dead
 * controls — is fully covered by this handler (attached records via
 * stopForeground, detached ones via the direct-cancel fallback; both
 * measured). Full record: `.ai-dlc/issue-108/plan.md`.
 *
 * Observability: every lifecycle decision lands in logcat (the #82
 * click-log precedent) — the cancel request and its bounds, so a device
 * capture can tell "never asked", "asked but no record", and "cleared"
 * apart.
 */
object MediaNotificationGuard : MethodChannel.MethodCallHandler {

    const val CHANNEL_MEDIA_NOTIFICATION = "owntone_remote/media_notification"

    private const val TAG = "MediaNotificationGuard"

    private var channel: MethodChannel? = null
    private var appContext: Context? = null

    /** Called from OwntoneRemotePlugin.onAttachedToEngine. */
    fun attach(messenger: BinaryMessenger, context: Context) {
        appContext = context.applicationContext
        if (channel == null) {
            channel = MethodChannel(messenger, CHANNEL_MEDIA_NOTIFICATION).also {
                it.setMethodCallHandler(this)
            }
        }
        Log.i(TAG, "attached")
    }

    /** Called from OwntoneRemotePlugin.onDetachedFromEngine. */
    fun detach() {
        channel?.setMethodCallHandler(null)
        channel = null
        appContext = null
        Log.i(TAG, "detached")
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "cancel" -> {
                val record = ourRecord()
                Log.i(TAG, "cancel requested: record=${record?.id}")
                // Leave the foreground from inside the service — the
                // sanctioned removal path (see the class doc). The bridge
                // reaches audio_service's package-private instance; a null
                // instance means no service is up (nothing to clear through
                // the FGS path).
                val issued = AudioServiceBridge.stopForegroundRemove()
                val after = ourRecord()
                val afterAttached = after != null &&
                    (after.notification.flags and Notification.FLAG_FOREGROUND_SERVICE != 0)
                Log.i(
                    TAG,
                    "cancel result: stopForeground=$issued before=${record?.id} " +
                        "after=${after?.id} attachedAfter=$afterAttached",
                )
                if (after != null && !afterAttached) {
                    // A detached record is not FGS-protected: the refusal
                    // applies only to live FGS records, so a direct cancel
                    // is sanctioned here. Covers "no service instance" and
                    // the revoked-then-disconnected shape.
                    notificationManager()?.cancel(after.id)
                }
                result.success(issued || after == null)
            }
            else -> result.notImplemented()
        }
    }

    private fun notificationManager(): NotificationManager? =
        appContext?.getSystemService(Context.NOTIFICATION_SERVICE)
            as? NotificationManager

    /** Our media record among the active notifications, if one is posted. */
    private fun ourRecord(): StatusBarNotification? {
        val nm = notificationManager() ?: return null
        val pkg = appContext?.packageName ?: return null
        return nm.activeNotifications.firstOrNull { it.packageName == pkg }
    }
}
