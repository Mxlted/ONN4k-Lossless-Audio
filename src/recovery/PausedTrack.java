import java.io.BufferedReader;
import java.io.IOException;
import java.io.InputStreamReader;
import java.util.List;

/**
 * Short-lived app_process entry point. Android 14 exposes privileged playback
 * configurations (including paused tracks) to callers with MODIFY_AUDIO_ROUTING.
 * Normally the proxy controls one AudioTrack. On the tested Stremio build,
 * stopping just that track can leave HDMI in TrueHD. A short seek and return
 * can release the output without leaving the player in its stopped state.
 * All non-SDK methods are optional. If unavailable, leave playback alone.
 */
public final class PausedTrack {
    private static final int AUDIO_TRACK = 1;
    private static final int IDLE = 1;
    private static final int STARTED = 2;
    private static final int PAUSED = 3;
    private static final int SESSION_PAUSED = 2;
    private static final int PLAYBACK_LOCAL = 1;
    private static final int WINDOWING_MODE_PINNED = 2;
    private static final String STREMIO = "com.stremio.one";
    private static final long ACTION_SEEK_TO = 256L;
    private static final long SEEK_MS = 2000;
    private static final long END_MARGIN_MS = 1000;
    private static final long MAX_PAUSE_AGE_MS = 15_000;
    private static final long SKIPPED = -1, STOP_SENT = 0;

    private static Object call(Object obj, String name) throws ReflectiveOperationException {
        return obj.getClass().getMethod(name).invoke(obj);
    }

    private static int number(Object obj, String name) throws ReflectiveOperationException {
        return (Integer) call(obj, name);
    }

    private static Object pausedTrack(Object manager, int pid, int session, boolean handoff,
                                      boolean allowIdle)
            throws ReflectiveOperationException {
        if (pid <= 1 || session <= 0) return null;
        List<?> players = (List<?>) call(manager, "getActivePlaybackConfigurations");
        Object match = null;
        for (Object player : players) {
            int state = number(player, "getPlayerState");
            if (state == STARTED && (!handoff || number(player, "getClientPid") == pid)) return null;
            if (number(player, "getClientPid") != pid || number(player, "getSessionId") != session)
                continue;
            if (match != null || (state != PAUSED && !(allowIdle && state == IDLE))
                    || number(player, "getPlayerType") != AUDIO_TRACK)
                return null;
            match = player;
        }
        if (match != null && handoff) {
            int uid = number(match, "getClientUid");
            for (Object player : players) {
                if (player == match) continue;
                int state = number(player, "getPlayerState");
                if ((state == STARTED || state == PAUSED) && number(player, "getClientUid") == uid)
                    return null;
            }
        }
        return match;
    }

    static boolean requestStop(Object manager, int pid, int session) throws ReflectiveOperationException {
        Object match = pausedTrack(manager, pid, session, false, false);
        if (match == null) return false;
        Object proxy = call(match, "getPlayerProxy");
        if (proxy == null) return false;
        call(proxy, "stop");
        return true;
    }

    // The user can return to the movie during app_process startup. Check again
    // after that delay, including PiP, without reading any media metadata.
    static boolean awayFromStremio(Object activity) throws ReflectiveOperationException {
        List<?> tasks = (List<?>) activity.getClass().getMethod("getRunningTasks", int.class)
                .invoke(activity, 16);
        boolean visible = false;
        for (Object task : tasks) {
            if (!(Boolean) call(task, "isVisible")) continue;
            Object top = task.getClass().getField("topActivity").get(task);
            if (top == null || task.getClass().getField("userId").getInt(task) != 0
                    || number(task, "getWindowingMode") == WINDOWING_MODE_PINNED
                    || STREMIO.equals(call(top, "getPackageName"))) return false;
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
    // Never pass a media position, a title or a URL back to the listener.
    static long requestHandoff(Object audio, Object activity, List<?> controllers, int pid,
                               int session, long now, long retryPause) throws ReflectiveOperationException {
        Object target = null;
        for (Object controller : controllers) {
            if (!STREMIO.equals(call(controller, "getPackageName"))) continue;
            if (target != null) return SKIPPED;
            target = controller;
        }
        if (target == null) return SKIPPED;
        Object info = call(target, "getPlaybackInfo");
        if (info == null || number(info, "getPlaybackType") != PLAYBACK_LOCAL) return SKIPPED;
        int uid = number(call(target, "getSessionToken"), "getUid");
        Object controls = call(target, "getTransportControls");
        if (uid <= 0 || controls == null || !awayFromStremio(activity)) return SKIPPED;
        // Only after two physical HDMI checks may the replacement, still
        // unstarted AudioTrack qualify. Initial recovery always requires PAUSED.
        Object track = pausedTrack(audio, pid, session, true, retryPause > 0);
        if (track == null || number(track, "getClientUid") != uid) return SKIPPED;
        Object state = call(target, "getPlaybackState");
        if (state == null || number(state, "getState") != SESSION_PAUSED) return SKIPPED;
        long updated = (Long) call(state, "getLastPositionUpdateTime");
        long position = (Long) call(state, "getPosition");
        if (retryPause != 0) {
            if (retryPause != updated || updated <= 0 || now < updated || now - updated > 30_000)
                return SKIPPED;
        } else if (seekable(target, state, now, updated, position)) {
            // A 500 ms seek can reuse the stuck direct output. Seek farther
            // back, staying clear of zero, then restore the original position.
            long earlier = Math.max(500L, position - SEEK_MS);
            java.lang.reflect.Method seek = controls.getClass().getMethod("seekTo", long.class);
            if (!awayFromStremio(activity)) return SKIPPED;
            seek.invoke(controls, earlier);
            try {
                Thread.sleep(100);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
            Object latest = call(target, "getPlaybackState");
            if (latest == null || number(latest, "getState") != SESSION_PAUSED
                    || !awayFromStremio(activity)) return SKIPPED;
            long current = (Long) call(latest, "getPosition");
            if (current != position && current != earlier) return SKIPPED;
            seek.invoke(controls, position);
            return updated;
        }
        // Known non-seekable/old pause, or verified stuck HDMI after the seek.
        if (!awayFromStremio(activity)) return SKIPPED;
        call(controls, "stop");
        return STOP_SENT;
    }

    // The shell sends a single line only after all Home checks pass.
    // An empty pipe means cancellation. Never select a player on our own.
    static String[] readCandidate(BufferedReader input) throws IOException {
        String line = input.readLine();
        if (line == null || line.length() > 21 || !line.matches("[1-9][0-9]* [1-9][0-9]*"))
            return null;
        return line.split(" ");
    }

    private static int recoverStremio(Object audio, String[] args, boolean waiting)
            throws ReflectiveOperationException, IOException {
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
        if (waiting) {
            args = readCandidate(new BufferedReader(new InputStreamReader(System.in)));
            if (args == null) return 3;
        }
        int pid = Integer.parseInt(args[0]), session = Integer.parseInt(args[1]);
        long retry = waiting ? 0 : Long.parseLong(args[3]);
        if (!waiting && retry <= 0) return 2;
        List<?> controllers = (List<?>) sessions.getClass()
                .getMethod("getActiveSessions", Class.forName("android.content.ComponentName"))
                .invoke(sessions, new Object[]{null});
        long now = (Long) Class.forName("android.os.SystemClock").getMethod("elapsedRealtime").invoke(null);
        long result = requestHandoff(audio, activity, controllers, pid, session, now, retry);
        if (result > 0) System.out.println("seek " + pid + " " + session + " " + result);
        return result == SKIPPED ? 1 : 0;
    }

    public static void main(String[] args) {
        boolean waiting = args.length == 1 && "--stremio".equals(args[0]);
        boolean handoff = waiting || (args.length == 4 && STREMIO.equals(args[2]));
        if (!handoff && args.length != 2) System.exit(2);
        try {
            Class<?> looper = Class.forName("android.os.Looper");
            if (looper.getMethod("myLooper").invoke(null) == null)
                looper.getMethod(handoff ? "prepareMainLooper" : "prepare").invoke(null);
            Object audio = Class.forName("android.media.AudioManager").getConstructor().newInstance();
            if (handoff) System.exit(recoverStremio(audio, args, waiting));
            int pid = Integer.parseInt(args[0]), session = Integer.parseInt(args[1]);
            System.exit(requestStop(audio, pid, session) ? 0 : 1);
        } catch (ReflectiveOperationException | IOException | RuntimeException | LinkageError e) {
            System.err.println("Home recovery unavailable: " + e.getClass().getSimpleName());
            System.exit(2);
        }
    }
}
