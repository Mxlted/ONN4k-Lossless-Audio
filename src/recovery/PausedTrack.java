import java.io.BufferedReader;
import java.io.IOException;
import java.io.InputStreamReader;
import java.util.List;

/**
 * Short-lived app_process entry point. Android 14 exposes privileged playback
 * configurations (including paused tracks) to callers with MODIFY_AUDIO_ROUTING.
 * A seekable paused session can let go of its direct output on a seek.
 * Players that remove their session on Home need a separate, silent PCM
 * track to let the HDMI driver switch back to ordinary audio.
 * All non-SDK methods are optional. If unavailable, leave playback alone.
 */
public final class PausedTrack {
    private static final int AUDIO_TRACK = 1;
    private static final int IDLE = 1;
    private static final int STARTED = 2;
    private static final int PAUSED = 3;
    private static final int SESSION_PAUSED = 2, SESSION_PLAYING = 3;
    private static final int PLAYBACK_LOCAL = 1;
    private static final int WINDOWING_MODE_PINNED = 2;
    private static final long ACTION_SEEK_TO = 256L;
    private static final long SEEK_MS = 2000;
    private static final long END_MARGIN_MS = 1000;
    private static final long MAX_PAUSE_AGE_MS = 15_000;
    static final long WAIT_FOR_PAUSE = -2;
    private static final long SKIPPED = -1, USE_PCM = 0;
    private static final int STREAM_MUSIC = 3, CHANNEL_OUT_5POINT1 = 0xfc;
    private static final int PCM_16BIT = 2, MODE_STREAM = 1, INITIALIZED = 1;
    private static final int BUFFER_BYTES = 4096 * 6 * 2;

    private static Object call(Object obj, String name) throws ReflectiveOperationException {
        return obj.getClass().getMethod(name).invoke(obj);
    }

    private static int number(Object obj, String name) throws ReflectiveOperationException {
        return (Integer) call(obj, name);
    }

    private static Object pausedTrack(Object manager, int pid, int session, int uid, boolean allowIdle)
            throws ReflectiveOperationException {
        if (pid <= 1 || session <= 0 || uid <= 0 || uid >= 100000) return null;
        List<?> players = (List<?>) call(manager, "getActivePlaybackConfigurations");
        Object match = null;
        for (Object player : players) {
            int state = number(player, "getPlayerState");
            if (state == STARTED && number(player, "getClientPid") == pid) return null;
            if (number(player, "getClientPid") != pid || number(player, "getSessionId") != session)
                continue;
            if (match != null || (state != PAUSED && !(allowIdle && state == IDLE))
                    || number(player, "getPlayerType") != AUDIO_TRACK)
                return null;
            match = player;
        }
        if (match != null) {
            if (number(match, "getClientUid") != uid) return null;
            for (Object player : players) {
                if (player == match) continue;
                int state = number(player, "getPlayerState");
                if ((state == STARTED || state == PAUSED) && number(player, "getClientUid") == uid)
                    return null;
            }
        }
        return match;
    }

    // The user can return to the movie during app_process startup. Check again
    // after that delay, including PiP, without reading any media metadata.
    static boolean awayFromPlayer(Object activity, String source) throws ReflectiveOperationException {
        List<?> tasks = (List<?>) activity.getClass().getMethod("getRunningTasks", int.class)
                .invoke(activity, 16);
        boolean visible = false;
        for (Object task : tasks) {
            if (!(Boolean) call(task, "isVisible")) continue;
            Object top = task.getClass().getField("topActivity").get(task);
            if (top == null || task.getClass().getField("userId").getInt(task) != 0
                    || number(task, "getWindowingMode") == WINDOWING_MODE_PINNED
                    || source.equals(call(top, "getPackageName"))) return false;
            visible = true;
        }
        return visible;
    }

    private static boolean seekable(Object controller, Object state, long now, long updated,
                                    long position) throws ReflectiveOperationException {
        if (updated <= 0 || updated > now || now - updated > MAX_PAUSE_AGE_MS
                || position < END_MARGIN_MS || ((Long) call(state, "getActions") & ACTION_SEEK_TO) == 0)
            return false;
        Object meta = call(controller, "getMetadata");
        if (meta == null) return false;
        long duration = (Long) meta.getClass().getMethod("getLong", String.class)
                .invoke(meta, "android.media.metadata.DURATION");
        return duration > position && duration - position >= END_MARGIN_MS;
    }

    // A positive result identifies this particular pause by elapsed realtime.
    // Zero selects PCM. A negative result cancels without touching audio.
    static long requestHandoff(Object audio, Object activity, List<?> controllers, String source,
                               int uid, int pid, int session, long now, long retryPause)
            throws ReflectiveOperationException {
        if (retryPause < 0 || !awayFromPlayer(activity, source)
                || pausedTrack(audio, pid, session, uid, retryPause > 0) == null) return SKIPPED;
        Object target = null;
        for (Object controller : controllers) {
            if (!source.equals(call(controller, "getPackageName"))) continue;
            if (target != null) return SKIPPED;
            target = controller;
        }
        // A player can unregister its controller on Home while leaving the
        // paused bitstream open. Never borrow another app's controller.
        if (target == null) return retryPause == 0 ? USE_PCM : SKIPPED;
        Object info = call(target, "getPlaybackInfo");
        if (info == null || number(info, "getPlaybackType") != PLAYBACK_LOCAL ||
                number(call(target, "getSessionToken"), "getUid") != uid) return SKIPPED;
        Object state = call(target, "getPlaybackState");
        // A player can pause its AudioTrack just before publishing the pause
        // or unregistering the controller. Only retry before sending anything.
        if (state == null) return SKIPPED;
        int playback = number(state, "getState");
        if (playback == SESSION_PLAYING && retryPause == 0) return WAIT_FOR_PAUSE;
        if (playback != SESSION_PAUSED) return SKIPPED;
        long updated = (Long) call(state, "getLastPositionUpdateTime");
        long position = (Long) call(state, "getPosition");
        if (retryPause != 0) {
            if (retryPause != updated || updated <= 0 || now < updated || now - updated > 30_000)
                return SKIPPED;
        } else if (seekable(target, state, now, updated, position)) {
            // A 500 ms seek can reuse the stuck direct output. Seek farther
            // back, staying clear of zero, then restore the original position.
            Object controls = call(target, "getTransportControls");
            if (controls == null) return USE_PCM;
            long earlier = Math.max(500L, position - SEEK_MS);
            java.lang.reflect.Method seek = controls.getClass().getMethod("seekTo", long.class);
            if (!awayFromPlayer(activity, source)
                    || pausedTrack(audio, pid, session, uid, false) == null) return SKIPPED;
            seek.invoke(controls, earlier);
            try {
                Thread.sleep(100);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
            Object latest = call(target, "getPlaybackState");
            if (latest == null || number(latest, "getState") != SESSION_PAUSED
                    || !awayFromPlayer(activity, source)) return SKIPPED;
            long current = (Long) call(latest, "getPosition");
            if (current != position && current != earlier) return SKIPPED;
            seek.invoke(controls, position);
            return updated;
        }
        return USE_PCM;
    }

    // Android mixes ordinary stereo effects into the stuck stream. A 5.1
    // AudioTrack uses the separate direct PCM path on the supported boxes.
    // Its two buffers contain only zeroes (about 171 ms in total). We never
    // change system settings, request audio focus or stop another player.
    static boolean writeSilence(Object track, Object audio, Object activity, String source,
                                int uid, int pid, int session, boolean retry)
            throws ReflectiveOperationException {
        try {
            if (number(track, "getState") != INITIALIZED) return false;
            byte[] silence = new byte[BUFFER_BYTES];
            java.lang.reflect.Method write = track.getClass()
                    .getMethod("write", byte[].class, int.class, int.class);
            // Opening the output can take time. Cancel if playback or the
            // visible app changed in the meantime.
            if (!awayFromPlayer(activity, source)
                    || pausedTrack(audio, pid, session, uid, retry) == null) return false;
            call(track, "play");
            for (int i = 0; i < 2; i++) {
                if ((Integer) write.invoke(track, silence, 0, silence.length) != silence.length)
                    return false;
            }
            try {
                Thread.sleep(125);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                return false;
            }
            call(track, "stop");
            return true;
        } finally {
            call(track, "release");
        }
    }

    // Input travels over a private pipe, never the command line or log.
    static String[] readCandidate(BufferedReader input) throws IOException {
        String line = input.readLine();
        if (line == null || line.length() > 320 ||
                !line.matches("[1-9][0-9]{0,9} [1-9][0-9]{0,9} [A-Za-z0-9_]+(\\.[A-Za-z0-9_]+)*( [1-9][0-9]{0,18})?"))
            return null;
        return line.split(" ");
    }

    private static int recover(Object audio) throws ReflectiveOperationException, IOException {
        Object thread = Class.forName("android.app.ActivityThread").getMethod("systemMain").invoke(null);
        Object context = call(thread, "getSystemContext");
        // Standalone app_process on Android 14 lacks the zygote's media initializer.
        Class<?> init = Class.forName("android.media.MediaFrameworkPlatformInitializer");
        if (init.getMethod("getMediaServiceManager").invoke(null) == null) {
            Class<?> service = Class.forName("android.media.MediaServiceManager");
            init.getMethod("setMediaServiceManager", service).invoke(null, service.getConstructor().newInstance());
        }
        java.lang.reflect.Method getService = Class.forName("android.content.Context")
                .getMethod("getSystemService", String.class);
        Object sessions = getService.invoke(context, "media_session");
        Object activity = getService.invoke(context, "activity");
        // Start the VM and initialize Binder while the shell checks HDMI.
        // All session, task and playback queries must use fresh data afterward.
        String[] args = readCandidate(new BufferedReader(new InputStreamReader(System.in)));
        if (args == null) return 3;
        int pid = Integer.parseInt(args[0]), session = Integer.parseInt(args[1]);
        String source = args[2];
        long retry = args.length == 4 ? Long.parseLong(args[3]) : 0;
        Object packages = call(context, "getPackageManager");
        int uid = (Integer) Class.forName("android.content.pm.PackageManager")
                .getMethod("getPackageUid", String.class, int.class).invoke(packages, source, 0);
        java.lang.reflect.Method active = sessions.getClass()
                .getMethod("getActiveSessions", Class.forName("android.content.ComponentName"));
        java.lang.reflect.Method clock = Class.forName("android.os.SystemClock").getMethod("elapsedRealtime");
        long result;
        for (int attempt = 0; ; attempt++) {
            List<?> controllers = (List<?>) active.invoke(sessions, new Object[]{null});
            long now = (Long) clock.invoke(null);
            result = requestHandoff(audio, activity, controllers, source, uid, pid, session, now, retry);
            if (result != WAIT_FOR_PAUSE || attempt == 2) break;
            try {
                Thread.sleep(250);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                return 1;
            }
        }
        if (result < 0) return 1;
        if (result == USE_PCM) {
            Object track = Class.forName("android.media.AudioTrack")
                    .getConstructor(int.class, int.class, int.class, int.class, int.class, int.class)
                    .newInstance(STREAM_MUSIC, 48000, CHANNEL_OUT_5POINT1, PCM_16BIT, BUFFER_BYTES, MODE_STREAM);
            if (!writeSilence(track, audio, activity, source, uid, pid, session, retry > 0)) return 1;
            System.out.println("pcm");
        } else {
            System.out.println("seek " + pid + " " + session + " " + result);
        }
        return 0;
    }

    public static void main(String[] args) {
        if (args.length != 1 || !"--handoff".equals(args[0])) System.exit(2);
        try {
            Class<?> looper = Class.forName("android.os.Looper");
            if (looper.getMethod("myLooper").invoke(null) == null)
                looper.getMethod("prepareMainLooper").invoke(null);
            Object audio = Class.forName("android.media.AudioManager").getConstructor().newInstance();
            System.exit(recover(audio));
        } catch (ReflectiveOperationException | IOException | RuntimeException | LinkageError e) {
            System.err.println("Home recovery unavailable: " + e.getClass().getSimpleName());
            System.exit(2);
        }
    }
}
