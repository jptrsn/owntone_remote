package com.ryanheise.audioservice;

import android.app.Service;

/**
 * Issue #108 (honest-card rule): bridge for the package-private
 * {@code AudioService.instance} of audio_service 0.18.19.
 *
 * <p>Why this file lives in audio_service's package: {@code
 * AudioService.instance} is package-private ({@code static AudioService
 * instance;} — AudioService.java in 0.18.19), and the honest-card clear
 * needs {@link Service#stopForeground(int)} on that exact instance. This
 * must be a <b>Java</b> file: the Kotlin compiler does not resolve Java
 * package-private members at all (no package-private visibility model),
 * even from Kotlin code in the same package — measured 2026-12-10
 * ("Unresolved reference 'instance'"). Java's own rules allow it.
 *
 * <p>Why not reflection over the field: reflection fails silently if a
 * plugin upgrade renames the field; this bridge fails the BUILD when that
 * happens — the loud direction. R8 (if it is ever enabled) rewrites both
 * sides consistently, being one program.
 *
 * <p>What it is for: NotificationManagerService forbids client
 * applications from cancelling their own foreground-service notification
 * ("Don't allow client applications to cancel foreground service notis" —
 * and a measured no-op on the Pixel 6, 2026-12-10). The only app-side path
 * that removes the media card while the mirror must keep running is
 * therefore leaving the foreground: {@code
 * stopForeground(STOP_FOREGROUND_REMOVE)} cancels the notification and
 * removes it from display (SDK docs) while the service keeps running as a
 * started service. Reconnection re-enters the foreground through
 * audio_service's own playing-edge wake ({@code enterPlayingState}), a path
 * measured working from background on the Pixel 6 (2026-12-10 18:04
 * revoke → re-assert sequence).
 */
public final class AudioServiceBridge {

    private AudioServiceBridge() {
    }

    /**
     * Leaves {@link AudioService} foreground, removing its notification.
     *
     * @return whether the service instance was reachable. False means no
     *     service is up — there is no FGS card to clear, and the caller's
     *     fallbacks (a direct cancel of a detached remnant record) still
     *     apply.
     */
    public static boolean stopForegroundRemove() {
        AudioService service = AudioService.instance;
        if (service == null) {
            return false;
        }
        service.stopForeground(Service.STOP_FOREGROUND_REMOVE);
        return true;
    }
}
