import java.io.BufferedReader;
import java.io.StringReader;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

public class PausedTrackTest {
    public static class Player {
        int pid = 42, uid = 10117, session = 73, type = 1, state = 3, stops;
        boolean proxy = true;
        public int getClientPid() { return pid; }
        public int getClientUid() { return uid; }
        public int getSessionId() { return session; }
        public int getPlayerType() { return type; }
        public int getPlayerState() { return state; }
        public Player getPlayerProxy() { return proxy ? this : null; }
        public void stop() { stops++; }
    }

    public static class Task {
        public int userId;
        public Task topActivity = this;
        String pkg = "other.app";
        int mode = 1;
        boolean visible = true;
        public String getPackageName() { return pkg; }
        public boolean isVisible() { return visible; }
        public int getWindowingMode() { return mode; }
        public List<Task> getRunningTasks(int limit) { return List.of(this); }
    }

    public static class Session {
        String pkg = "com.stremio.one";
        int uid = 10117, playback = 1, state = 2, stops;
        long updated = 9000, position = 85000, actions = 772, duration = 120000;
        final List<Long> seeks = new ArrayList<>();
        Runnable afterSeek;
        public long getLastPositionUpdateTime() { return updated; }
        public long getPosition() { return position; }
        public long getActions() { return actions; }
        public Session getMetadata() { return this; }
        public long getLong(String key) {
            if (!"android.media.metadata.DURATION".equals(key)) throw new AssertionError(key);
            return duration;
        }
        public void seekTo(long value) {
            seeks.add(value);
            if (afterSeek != null) afterSeek.run();
        }
        public int getState() { return state; }
        public int getUid() { return uid; }
        public String getPackageName() { return pkg; }
        public int getPlaybackType() { return playback; }
        public Session getSessionToken() { return this; }
        public Session getPlaybackInfo() { return this; }
        public Session getTransportControls() { return this; }
        public Session getPlaybackState() { return state < 0 ? null : this; }
        public void stop() { stops++; }
    }

    private final Player[] players;
    PausedTrackTest(Player... players) { this.players = players; }
    public List<Player> getActivePlaybackConfigurations() { return Arrays.asList(players); }

    static void check(boolean eligible, Player... items) throws Exception {
        if (PausedTrack.requestStop(new PausedTrackTest(items), 42, 73) != eligible)
            throw new AssertionError("Unexpected decision");
        for (Player item : items) {
            if (item.stops != (eligible && item == items[0] ? 1 : 0))
                throw new AssertionError("Wrong player stopped");
        }
    }

    static void handoff(boolean eligible, PausedTrackTest audio, Task task, Session... sessions)
            throws Exception {
        for (Session session : sessions) {
            session.stops = 0;
            session.seeks.clear();
        }
        long result = PausedTrack.requestHandoff(audio, task, Arrays.asList(sessions), 42, 73, 14000, 0);
        if (result != (eligible ? 9000 : -1))
            throw new AssertionError("Unexpected session decision");
        for (Session session : sessions) {
            List<Long> expected = eligible && session.pkg.equals("com.stremio.one")
                    ? List.of(83000L, 85000L) : List.of();
            if (session.stops != 0 || !session.seeks.equals(expected))
                throw new AssertionError("Wrong session or seek");
        }
        for (Player player : audio.players) {
            if (player.stops != 0) throw new AssertionError("Handoff touched an AudioTrack");
        }
    }

    static void checkSeekRecovery() throws Exception {
        Player track = new Player();
        Task task = new Task();
        PausedTrackTest audio = new PausedTrackTest(track);
        for (String problem : List.of("old", "unknown", "not seekable", "no duration", "start", "end")) {
            Session s = new Session();
            switch (problem) {
                case "old": s.updated = 1000; break;
                case "unknown": s.position = -1; break;
                case "not seekable": s.actions = 516; break;
                case "no duration": s.duration = 0; break;
                case "start": s.position = 300; break;
                case "end": s.position = s.duration - 100; break;
            }
            if (PausedTrack.requestHandoff(audio, task, List.of(s), 42, 73, 20000, 0) != 0
                    || s.stops != 1 || !s.seeks.isEmpty()) throw new AssertionError(problem);
        }
        for (String change : List.of("return", "playing", "skip", "PiP")) {
            Session s = new Session();
            s.afterSeek = () -> {
                switch (change) {
                    case "return": task.pkg = s.pkg; break;
                    case "playing": s.state = 3; break;
                    case "skip": s.position += 9000; break;
                    case "PiP": task.mode = 2; break;
                }
            };
            if (PausedTrack.requestHandoff(audio, task, List.of(s), 42, 73, 14000, 0) != -1
                    || s.stops != 0 || !s.seeks.equals(List.of(83000L))) throw new AssertionError(change);
            task.mode = 1;
            task.pkg = "other.app";
        }
        Session nearStart = new Session();
        nearStart.position = 1250;
        if (PausedTrack.requestHandoff(audio, task, List.of(nearStart), 42, 73, 14000, 0) != 9000
                || !nearStart.seeks.equals(List.of(500L, 1250L)) || nearStart.stops != 0)
            throw new AssertionError("Seek before start or original position lost");
        Session source = new Session();
        source.afterSeek = () -> source.position = source.seeks.get(source.seeks.size() - 1);
        handoff(true, audio, task, source);
        track.state = 1; // replacement AudioTrack, allocated but not started
        handoff(false, audio, task, source);
        for (long retry : new long[]{8999, 9001}) {
            if (PausedTrack.requestHandoff(audio, task, List.of(source), 42, 73, 18000, retry) != -1)
                throw new AssertionError("Stopped a different pause");
        }
        if (PausedTrack.requestHandoff(audio, task, List.of(source), 42, 73, 55000, 9000) != -1)
            throw new AssertionError("Expired seek fallback");
        track.state = 2;
        if (PausedTrack.requestHandoff(audio, task, List.of(source), 42, 73, 18000, 9000) != -1)
            throw new AssertionError("Stopped a resumed track");
        track.state = 1;
        if (PausedTrack.requestHandoff(audio, task, List.of(source), 42, 73, 18000, 9000) != 0
                || source.stops != 1 || !source.seeks.isEmpty())
            throw new AssertionError("Stuck output fallback");
        System.out.println("Seek and return, playback changes, non-seekable media and bounded fallback passed");
    }

    static void checkCandidate() throws Exception {
        for (String bad : List.of("", "\n", "42\n", "42 0\n", "-1 73\n", "0 73\n",
                                  "42 73 101\n", "not a match\n", "42 73;\n")) {
            if (PausedTrack.readCandidate(new BufferedReader(new StringReader(bad))) != null)
                throw new AssertionError("Bad Home input accepted");
        }
        String[] candidate = PausedTrack.readCandidate(new BufferedReader(new StringReader("42 73\n")));
        if (!Arrays.equals(candidate, new String[]{"42", "73"})) throw new AssertionError("Lost match");
        System.out.println("Home helper accepts only a matched PID and session, cancellation passed");
    }

    static void checkStremio() throws Exception {
        Player paused = new Player(), playing = new Player();
        playing.pid++;
        playing.uid++;
        playing.state = 2;
        playing.session++;
        Session source = new Session(), next = new Session();
        next.pkg = "other.app";
        next.uid++;
        next.state = 3;
        Task task = new Task();
        PausedTrackTest audio = new PausedTrackTest(playing, paused);
        handoff(true, audio, task, next, source);
        handoff(false, audio, task, next);
        handoff(false, audio, task, source, new Session());
        handoff(false, new PausedTrackTest(), task, source);
        handoff(false, new PausedTrackTest(paused, new Player()), task, source);
        task.pkg = source.pkg;
        handoff(false, audio, task, source);
        task.pkg = next.pkg;
        task.visible = false;
        handoff(false, audio, task, source);
        task.visible = true;
        task.userId = 10;
        handoff(false, audio, task, source);
        task.userId = 0;
        task.mode = 2;
        handoff(false, audio, task, source);
        task.mode = 1;
        for (int state : new int[]{-1, 0, 1, 3, 6}) {
            source.state = state;
            handoff(false, audio, task, source);
        }
        source.state = 2;
        source.playback = 2;
        handoff(false, audio, task, source);
        source.playback = 1;
        paused.uid++;
        handoff(false, audio, task, source);
        paused.uid--;
        paused.state = 2;
        handoff(false, audio, task, source);
        paused.state = 3;
        paused.session++;
        handoff(false, audio, task, source);
        paused.session--;
        handoff(true, new PausedTrackTest(paused), task, source);
        playing.uid = paused.uid;
        handoff(false, audio, task, source);
        playing.state = 3;
        handoff(false, audio, task, source);
        System.out.println("Paused local Stremio session, concurrent PCM and handoff exclusions passed");
    }

    public static void main(String[] args) throws Exception {
        Player target = new Player(), other = new Player();
        check(false);
        check(false, target, other);
        other.pid++;
        check(false, other);
        other.state = 2;
        check(false, target, other);
        target.state = 2;
        check(false, target);
        target.state = 4;
        check(false, target);
        target.state = 3;
        target.type = 2;
        check(false, target);
        target.type = 1;
        target.session++;
        check(false, target);
        target.session--;
        target.proxy = false;
        check(false, target);
        target.proxy = true;
        other.state = 3;
        check(true, target, other);
        System.out.println("Paused AudioTrack proxy checks passed");
        checkStremio();
        checkSeekRecovery();
        checkCandidate();
    }
}
