import java.io.BufferedReader;
import java.io.StringReader;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Set;

public class PausedTrackTest {
    private static final String SOURCE = "org.example.player";
    public static class Player {
        int pid = 42, uid = 10117, session = 73, type = 1, state = 3, stops;
        public int getClientPid() { return pid; }
        public int getClientUid() { return uid; }
        public int getSessionId() { return session; }
        public int getPlayerType() { return type; }
        public int getPlayerState() { return state; }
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
        String pkg = SOURCE;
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

    private Player[] players;
    private Set<String> mixers = Set.of();
    PausedTrackTest(Player... players) { this.players = players; }
    public List<Player> getActivePlaybackConfigurations() { return Arrays.asList(players); }

    static long decide(PausedTrackTest audio, Task task, List<Session> sessions,
                       int pid, int session, long now, long retry) throws Exception {
        return PausedTrack.requestHandoff(audio, task, sessions, SOURCE, 10117, pid, session, now, retry, audio.mixers);
    }

    static void handoff(boolean eligible, PausedTrackTest audio, Task task, Session... sessions)
            throws Exception {
        for (Session session : sessions) {
            session.stops = 0;
            session.seeks.clear();
        }
        long result = decide(audio, task, Arrays.asList(sessions), 42, 73, 14000, 0);
        if (result != (eligible ? 9000 : -1))
            throw new AssertionError("Unexpected session decision");
        for (Session session : sessions) {
            List<Long> expected = eligible && session.pkg.equals(SOURCE)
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
        for (String problem : List.of("old", "unknown", "not seekable", "no duration",
                                      "unknown duration", "start", "end")) {
            Session s = new Session();
            switch (problem) {
                case "old": s.updated = 1000; break;
                case "unknown": s.position = -1; break;
                case "not seekable": s.actions = 516; break;
                case "no duration": s.duration = 0; break;
                case "unknown duration": s.duration = -1; break;
                case "start": s.position = 300; break;
                case "end": s.position = s.duration - 100; break;
            }
            if (decide(audio, task, List.of(s), 42, 73, 20000, 0) != 0
                    || s.stops != 0 || !s.seeks.isEmpty()) throw new AssertionError(problem);
        }
        for (String change : List.of("return", "playing", "skip", "PiP", "resumed track", "same UID")) {
            Session s = new Session();
            s.afterSeek = () -> {
                switch (change) {
                    case "return": task.pkg = s.pkg; break;
                    case "playing": s.state = 3; break;
                    case "resumed track": track.state = 2; break;
                    case "same UID":
                        Player resumed = new Player();
                        resumed.pid = 99;
                        resumed.state = 2;
                        audio.players = new Player[]{resumed};
                        break;
                    case "skip": s.position += 9000; break;
                    case "PiP": task.mode = 2; break;
                }
            };
            if (decide(audio, task, List.of(s), 42, 73, 14000, 0) != -1
                    || s.stops != 0 || !s.seeks.equals(List.of(83000L))) throw new AssertionError(change);
            task.mode = 1;
            task.pkg = "other.app";
            track.state = 3;
            audio.players = new Player[]{track};
        }
        for (String change : List.of("release", "idle", "other UID")) {
            audio.mixers = change.equals("other UID") ? Set.of("77:73") : Set.of();
            Session s = new Session();
            s.afterSeek = () -> {
                Player replacement = new Player();
                replacement.state = 1;
                if (change.equals("other UID")) {
                    replacement.pid = 77;
                    replacement.uid = 10118;
                    replacement.state = 2;
                }
                audio.players = change.equals("release") ? new Player[0] : new Player[]{replacement};
            };
            handoff(true, audio, task, s);
            audio.players = new Player[]{track};
        }
        audio.mixers = Set.of();
        Session nearStart = new Session();
        nearStart.position = 1250;
        if (decide(audio, task, List.of(nearStart), 42, 73, 14000, 0) != 9000
                || !nearStart.seeks.equals(List.of(500L, 1250L)) || nearStart.stops != 0)
            throw new AssertionError("Seek before start or original position lost");
        Session source = new Session();
        source.afterSeek = () -> source.position = source.seeks.get(source.seeks.size() - 1);
        handoff(true, audio, task, source);
        track.state = 1; // replacement AudioTrack, allocated but not started
        handoff(false, audio, task, source);
        for (long retry : new long[]{8999, 9001}) {
            if (decide(audio, task, List.of(source), 42, 73, 18000, retry) != -1)
                throw new AssertionError("Stopped a different pause");
        }
        if (decide(audio, task, List.of(source), 42, 73, 55000, 9000) != -1)
            throw new AssertionError("Expired seek fallback");
        track.state = 2;
        if (decide(audio, task, List.of(source), 42, 73, 18000, 9000) != -1)
            throw new AssertionError("Stopped a resumed track");
        track.state = 1;
        if (decide(audio, task, List.of(source), 42, 73, 18000, 9000) != 0
                || source.stops != 0 || !source.seeks.isEmpty())
            throw new AssertionError("Stuck output fallback");
        System.out.println("Seek and return, playback changes, non-seekable media and bounded fallback passed");
    }

    static void checkCandidate() throws Exception {
        for (String bad : List.of("", "\n", "42\n", "42 0 pkg\n", "-1 73 pkg\n", "0 73 app\n",
                                  "42 73\n", "42 73 bad/name\n", "42 73 .test", "42 73 a..b",
                                  "42 73 good.app 0", "42 73 good.app -1", "42 73 app;cmd",
                                  "42 73 a.b 99 ignored", "9".repeat(330))) {
            if (PausedTrack.readCandidate(new BufferedReader(new StringReader(bad))) != null)
                throw new AssertionError("Bad Home input accepted");
        }
        for (String good : List.of("42 73 org.example.video", "42 73 com.plexapp.android 12345")) {
            String[] result = PausedTrack.readCandidate(new BufferedReader(new StringReader(good)));
            if (!Arrays.equals(result, good.split(" "))) throw new AssertionError("Lost match");
        }
        System.out.println("Matched PID, session and package input and cancellation passed");
    }

    static void checkSessions() throws Exception {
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
        audio.mixers = Set.of("43:74");
        handoff(true, audio, task, next, source);
        if (decide(audio, task, List.of(next), 42, 73, 14000, 0) != 0 ||
                next.stops != 0 || !next.seeks.isEmpty())
            throw new AssertionError("Missing controller must use independent PCM");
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
        source.state = 3;
        if (decide(audio, task, List.of(source), 42, 73, 14000, 0) != PausedTrack.WAIT_FOR_PAUSE ||
                !source.seeks.isEmpty() || source.stops != 0)
            throw new AssertionError("Active controller should be rechecked without commands");
        for (int state : new int[]{-1, 0, 1, 6}) {
            source.state = state;
            handoff(false, audio, task, source);
        }
        source.state = 2;
        source.playback = 2;
        handoff(false, audio, task, source);
        source.playback = 1;
        source.uid++;
        handoff(false, audio, task, source);
        source.uid--;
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
        System.out.println("Paused local session, concurrent PCM and handoff exclusions passed");
    }

    public static class Silence {
        int state = 1, written, plays, stops, releases;
        boolean shortWrite, fail;
        public int getState() { return state; }
        public void play() { plays++; }
        public int write(byte[] data, int offset, int count) {
            if (fail) throw new IllegalStateException("audio unavailable");
            if (offset != 0 || count != 4096 * 6 * 2 || data.length != count)
                throw new AssertionError("Unexpected PCM size");
            for (byte b : data) if (b != 0) throw new AssertionError("Audible data");
            written += count;
            return shortWrite ? 0 : count;
        }
        public void stop() { stops++; }
        public void release() { releases++; }
    }

    static void checkIndependentPcm() throws Exception {
        for (String pkg : List.of("com.plexapp.android", "com.stremio.one", "tv.new.video")) {
            Task task = new Task();
            Player paused = new Player(), other = new Player();
            other.uid++;
            other.pid++;
            other.state = 2;
            PausedTrackTest audio = new PausedTrackTest(paused, other);
            audio.mixers = Set.of("43:73");
            Session controller = new Session();
            controller.pkg = pkg;
            if (PausedTrack.requestHandoff(audio, task, List.of(controller), pkg, 10117, 42, 73, 14000, 0, audio.mixers)
                    != 9000 || !controller.seeks.equals(List.of(83000L, 85000L)))
                throw new AssertionError("Seek should depend on capabilities");
            if (PausedTrack.requestHandoff(audio, task, List.of(), pkg, 10117, 42, 73, 14000, 0, audio.mixers)
                    != 0 || PausedTrack.requestHandoff(audio, task, List.of(), pkg, 10117, 42, 73, 14000, 9000, audio.mixers)
                    != -1) throw new AssertionError("Unexpected absent controller behavior");
            for (String scenario : List.of("success", "short", "throw", "init", "return", "PiP", "resume",
                                            "owner", "type", "session", "same player", "stopped")) {
                task.mode = 1;
                task.pkg = "other.app";
                paused.uid = 10117;
                paused.type = 1;
                paused.state = 3;
                paused.session = 73;
                other.uid = 10118;
                Silence silence = new Silence();
                switch (scenario) {
                    case "short": silence.shortWrite = true; break;
                    case "throw": silence.fail = true; break;
                    case "init": silence.state = 0; break;
                    case "return": task.pkg = pkg; break;
                    case "PiP": task.mode = 2; break;
                    case "resume": paused.state = 2; break;
                    case "owner": paused.uid++; break;
                    case "type": paused.type++; break;
                    case "session": paused.session++; break;
                    case "same player": other.uid = paused.uid; break;
                    case "stopped": paused.state = 4; break;
                }
                boolean result = false;
                try {
                    result = PausedTrack.writeSilence(silence, audio, task, pkg, 10117, 42, 73, false, audio.mixers);
                    if (silence.fail) throw new AssertionError("Expected write failure");
                } catch (java.lang.reflect.InvocationTargetException e) {
                    if (!silence.fail) throw e;
                }
                boolean expected = scenario.equals("success");
                if (result != expected || silence.releases != 1 || paused.stops != 0 || other.stops != 0 ||
                        silence.plays != (expected || silence.fail || silence.shortWrite ? 1 : 0) ||
                        (expected && (silence.stops != 1 || silence.written != 98304)))
                    throw new AssertionError("PCM guard or cleanup: " + scenario);
            }
        }
        System.out.println("Player-independent seek, missing session, silent PCM and cleanup passed");
    }

    static void checkLatePlayback() throws Exception {
        for (String invalid : List.of("", "42", "0:1", "1:0", "50:81,", "50:81 ignored", "~0:1",
                                      "~~50:81", "1".repeat(1025))) {
            try {
                PausedTrack.readMixers(new BufferedReader(new StringReader(invalid)));
                throw new AssertionError("Accepted invalid mixer input");
            } catch (java.io.IOException expected) {
                // A missing second line cannot authorize playback.
            }
        }
        if (!PausedTrack.readMixers(new BufferedReader(new StringReader("\n"))).isEmpty())
            throw new AssertionError("Unexpected mixer client");
        Player paused = new Player(), destination = new Player();
        destination.pid = 50;
        destination.session = 81;
        destination.uid++;
        destination.state = 2;
        PausedTrackTest audio = new PausedTrackTest(paused, destination);
        Task task = new Task();
        Session source = new Session();
        for (String allowed : List.of("", "50:810", "150:81", "50:82,51:81")) {
            audio.mixers = PausedTrack.readMixers(new BufferedReader(new StringReader(allowed + "\n")));
            for (long retry : new long[]{0, 9000}) {
                if (decide(audio, task, List.of(source), 42, 73, 14000, retry) != PausedTrack.NEW_PLAYBACK
                        || !source.seeks.isEmpty())
                    throw new AssertionError("Unconfirmed destination admitted");
                Silence silence = new Silence();
                if (PausedTrack.writeSilence(silence, audio, task, SOURCE, 10117, 42, 73, retry > 0, audio.mixers)
                        || silence.plays != 0 || silence.written != 0 || silence.releases != 1)
                    throw new AssertionError("PCM interrupted new playback");
            }
            if (decide(audio, task, List.of(), 42, 73, 14000, 0) != PausedTrack.NEW_PLAYBACK)
                throw new AssertionError("Missing controller bypassed new playback veto");
        }
        audio.mixers = PausedTrack.readMixers(new BufferedReader(new StringReader("142:337,50:81\n")));
        handoff(true, audio, task, source);
        audio.mixers = PausedTrack.readMixers(new BufferedReader(new StringReader("142:337,~50:81\n")));
        handoff(true, audio, task, source);
        if (decide(audio, task, List.of(), 42, 73, 14000, 0) != 0
                || !PausedTrack.writeSilence(new Silence(), audio, task, SOURCE, 10117, 42, 73, false, audio.mixers))
            throw new AssertionError("An empty AudioTrack blocked PCM recovery");
        destination.type = 2;
        if (decide(audio, task, List.of(), 42, 73, 14000, 0) != PausedTrack.NEW_PLAYBACK)
            throw new AssertionError("An unrelated player inherited an empty AudioTrack");
        destination.type = 1;
        audio.players = new Player[]{paused, destination, destination};
        if (decide(audio, task, List.of(), 42, 73, 14000, 0) != PausedTrack.NEW_PLAYBACK)
            throw new AssertionError("A second start reused the same empty track");
        audio.players = new Player[]{paused, destination};
        destination.uid = paused.uid;
        handoff(false, audio, task, source);
        destination.uid++;
        destination.state = 1;
        audio.mixers = Set.of();
        source.seeks.clear();
        source.afterSeek = () -> destination.state = 2;
        if (decide(audio, task, List.of(source), 42, 73, 14000, 0) != -1
                || !source.seeks.equals(List.of(83000L)))
            throw new AssertionError("Return seek raced new playback");
        System.out.println("Late destination veto, confirmed mixer identities and post-seek PCM guard passed");
    }

    public static void main(String[] args) throws Exception {
        checkSessions();
        checkSeekRecovery();
        checkCandidate();
        checkIndependentPcm();
        checkLatePlayback();
    }
}
