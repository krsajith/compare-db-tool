package com.taomish.comparedbtool;

import com.zaxxer.hikari.HikariDataSource;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.util.*;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * The load on the database while one {@code <explain monitor="true">} statement runs (PostgreSQL). A second connection samples the
 * statement's own backend and its parallel workers every monitor-ms (wait event: CPU, disk read, lock, ...), the other sessions of the
 * database (active, waiting for a lock, hidden from this account) and, at the start and the end, the database-wide counters
 * (blocks read and hit, temp files, deadlocks). Only reads statistics views; it never changes anything and never fails the explain:
 * if a view cannot be read the report says so.
 */
final class ActivityMonitor implements AutoCloseable {
    private static final Logger LOG = LoggerFactory.getLogger(ActivityMonitor.class);

    /** One process of the statement (the leader or a parallel worker) at one sampling moment. */
    record Process(String role, String state, String waitType, String waitEvent) {
        /** CPU when it runs and waits for nothing, else the wait event, else the plain state (for example "idle in transaction"). */
        String label() {
            if ("active".equals(state)) return waitType == null || waitType.isBlank() ? "CPU (running)" : waitType + ":" + waitEvent;
            return state == null ? "state hidden" : state;
        }
    }

    /** One sampling moment. otherActive etc. count the other client sessions of the database; blockers are the pids the statement waits for. */
    record Tick(long atMs, List<Process> processes, int otherSessions, int otherActive, int otherLockWaiting, int otherHidden, List<Long> blockers) {}

    /** Database-wide counters; the monitor reports the difference between the end and the start. */
    record Counters(long blksRead, long blksHit, long tempFiles, long tempBytes, long deadlocks, long commits, long rollbacks) {
        Counters minus(Counters o) {
            return new Counters(blksRead - o.blksRead, blksHit - o.blksHit, tempFiles - o.tempFiles, tempBytes - o.tempBytes, deadlocks - o.deadlocks,
                commits - o.commits, rollbacks - o.rollbacks);
        }
    }

    /** What a blocking session was doing when the statement waited for it. */
    record Blocker(long pid, String user, String application, String state, String query) {}

    record Report(int intervalMs, long runMs, List<Tick> ticks, Counters delta, List<Blocker> blockers, List<String> problems) {
        /** Share of all process-ticks (leader and workers) per label, largest first. */
        List<Map.Entry<String, Double>> shares() {
            Map<String, Integer> counts = new TreeMap<>();
            int total = 0;
            for (Tick t : ticks) for (Process p : t.processes()) { counts.merge(p.label(), 1, Integer::sum); total++; }
            final int all = total;
            return counts.entrySet().stream().map(e -> Map.entry(e.getKey(), all == 0 ? 0.0 : 100.0 * e.getValue() / all))
                .sorted((a, b) -> Double.compare(b.getValue(), a.getValue())).toList();
        }
        int maxWorkers() { return ticks.stream().mapToInt(t -> (int) t.processes().stream().filter(p -> p.role().equals("worker")).count()).max().orElse(0); }
        double averageOtherActive() { return ticks.stream().mapToInt(Tick::otherActive).average().orElse(0); }
        int maxOtherActive() { return ticks.stream().mapToInt(Tick::otherActive).max().orElse(0); }
        int maxOtherLockWaiting() { return ticks.stream().mapToInt(Tick::otherLockWaiting).max().orElse(0); }
        int maxHidden() { return ticks.stream().mapToInt(Tick::otherHidden).max().orElse(0); }
        long blockedTicks() { return ticks.stream().filter(t -> !t.blockers().isEmpty()).count(); }

        /** One line for the explain headline. */
        String headline() {
            if (ticks.isEmpty()) return "monitor: no sample taken (the statement was shorter than " + intervalMs + " ms; lower monitor-ms)";
            List<Map.Entry<String, Double>> s = shares();
            String top = String.join(", ", s.stream().limit(3).map(e -> e.getKey() + " " + String.format(Locale.ROOT, "%.0f%%", e.getValue())).toList());
            return "monitor: " + ticks.size() + " samples, " + top + "; up to " + maxWorkers() + " parallel workers; other active sessions avg "
                + String.format(Locale.ROOT, "%.1f", averageOtherActive()) + " (max " + maxOtherActive() + ")" + (blockedTicks() > 0 ? "; waited on a lock in " + blockedTicks() + " samples" : "");
        }

        String markdown() {
            StringBuilder md = new StringBuilder("## Load while the statement ran (monitor)\n\n");
            md.append("A second connection sampled the statement every ").append(intervalMs).append(" ms (").append(ticks.size()).append(" samples in ")
                .append(runMs).append(" ms). Counters marked database-wide include every session of the database, not only this statement.\n\n");
            if (!problems.isEmpty()) {
                md.append("Could not read:\n");
                for (String p : problems) md.append("- ").append(p.replace("|", "/")).append("\n");
                md.append("\n");
            }
            if (!ticks.isEmpty()) {
                md.append("### Where the statement spent its time (leader and parallel workers)\n\n| State or wait | Share of samples |\n|---|---:|\n");
                for (var e : shares()) md.append("| ").append(e.getKey()).append(" | ").append(String.format(Locale.ROOT, "%.0f%%", e.getValue())).append(" |\n");
                md.append("\n`CPU (running)` = executing, waiting for nothing. `IO:DataFileRead` = reading a table or index block that was not in memory. `Lock:*` = waiting for another session. ")
                    .append("`LWLock:*` and `IPC:*` = internal contention or waiting for parallel workers. `Client:*` = waiting for the client to take rows.\n\n");
                md.append("Parallel workers seen at most: ").append(maxWorkers()).append(".\n\n");
                md.append("### Other sessions in the database\n\n| | Average | Maximum |\n|---|---:|---:|\n| Active (running a statement) | ")
                    .append(String.format(Locale.ROOT, "%.1f", averageOtherActive())).append(" | ").append(maxOtherActive()).append(" |\n| Waiting for a lock | | ")
                    .append(maxOtherLockWaiting()).append(" |\n| Sessions this account cannot see into | | ").append(maxHidden()).append(" |\n\n");
                if (maxHidden() > 0) md.append("Some sessions are hidden from this database account, so the other-session numbers are a minimum.\n\n");
            }
            if (!blockers.isEmpty()) {
                md.append("### The statement waited for these sessions\n\n| Pid | User | Application | State | Query |\n|---:|---|---|---|---|\n");
                for (Blocker b : blockers) md.append("| ").append(b.pid()).append(" | ").append(cell(b.user())).append(" | ").append(cell(b.application())).append(" | ")
                    .append(cell(b.state())).append(" | ").append(cell(b.query())).append(" |\n");
                md.append("\n");
            }
            if (delta != null) {
                long reads = delta.blksRead(), hits = delta.blksHit();
                md.append("### Database-wide counters between start and end\n\n| Counter | Change |\n|---|---:|\n| Blocks read from disk or the OS cache | ").append(reads)
                    .append(" |\n| Blocks found in shared buffers | ").append(hits).append(" |\n| Buffer hit ratio | ")
                    .append(reads + hits == 0 ? "-" : String.format(Locale.ROOT, "%.2f%%", 100.0 * hits / (reads + hits))).append(" |\n| Temp files written | ").append(delta.tempFiles())
                    .append(" |\n| Temp bytes written | ").append(delta.tempBytes()).append(" |\n| Deadlocks | ").append(delta.deadlocks()).append(" |\n| Commits | ")
                    .append(delta.commits()).append(" |\n| Rollbacks | ").append(delta.rollbacks()).append(" |\n\n")
                    .append("PostgreSQL publishes these counters with a short delay, so a very short statement can show zero.\n\n");
            }
            md.append("Samples: `monitor.csv`.\n\n");
            return md.toString();
        }

        String csv() {
            StringBuilder out = new StringBuilder("at_ms,role,state,wait_type,wait_event,label,other_sessions,other_active,other_lock_waiting,other_hidden,blocked_by\n");
            for (Tick t : ticks) {
                String blocked = String.join(" ", t.blockers().stream().map(String::valueOf).toList());
                if (t.processes().isEmpty()) out.append(t.atMs()).append(",,,,,,").append(t.otherSessions()).append(',').append(t.otherActive()).append(',')
                    .append(t.otherLockWaiting()).append(',').append(t.otherHidden()).append(',').append(blocked).append('\n');
                for (Process p : t.processes())
                    out.append(t.atMs()).append(',').append(p.role()).append(',').append(nz(p.state())).append(',').append(nz(p.waitType())).append(',').append(nz(p.waitEvent())).append(',')
                        .append(p.label()).append(',').append(t.otherSessions()).append(',').append(t.otherActive()).append(',').append(t.otherLockWaiting()).append(',')
                        .append(t.otherHidden()).append(',').append(blocked).append('\n');
            }
            return out.toString();
        }
        private static String nz(String s) { return s == null ? "" : s; }
        private static String cell(String s) { return s == null ? "" : s.replace("|", "/").replaceAll("\\s+", " "); }
    }

    // ---------------------------------------------------------------- sampling

    private final HikariDataSource source;
    private final int intervalMs;
    private final Thread thread;
    private final CountDownLatch ready = new CountDownLatch(1);
    private final CountDownLatch pidKnown = new CountDownLatch(1);
    private volatile long pid = -1;
    private volatile boolean stop;
    private final List<Tick> ticks = Collections.synchronizedList(new ArrayList<>());
    private final Map<Long, Blocker> blockers = Collections.synchronizedMap(new LinkedHashMap<>());
    private final List<String> problems = Collections.synchronizedList(new ArrayList<>());
    private volatile Counters before, after;
    private long startedNs;

    private ActivityMonitor(HikariDataSource source, int intervalMs) {
        this.source = source; this.intervalMs = intervalMs;
        this.thread = new Thread(this::loop, "activity-monitor");
        this.thread.setDaemon(true);
    }

    /** Starts the sampler and waits (at most 10 s) until its connection is open and the start counters are read. */
    static ActivityMonitor start(HikariDataSource source, int intervalMs) {
        ActivityMonitor monitor = new ActivityMonitor(source, intervalMs);
        monitor.startedNs = System.nanoTime();
        monitor.thread.start();
        try { monitor.ready.await(10, TimeUnit.SECONDS); } catch (InterruptedException e) { Thread.currentThread().interrupt(); }
        return monitor;
    }

    /** The backend pid of the connection that runs the statement; call it right before the statement starts. */
    void statementStarts(long backendPid) { this.pid = backendPid; pidKnown.countDown(); }

    /** Stops the sampler, reads the end counters and returns the report. */
    Report finish() {
        stop = true;
        pidKnown.countDown();
        try { thread.join(15_000); } catch (InterruptedException e) { Thread.currentThread().interrupt(); }
        Counters delta = before != null && after != null ? after.minus(before) : null;
        return new Report(intervalMs, (System.nanoTime() - startedNs) / 1_000_000, List.copyOf(ticks), delta, List.copyOf(blockers.values()), List.copyOf(problems));
    }

    @Override public void close() { stop = true; pidKnown.countDown(); }

    private void loop() {
        try (Connection c = source.getConnection()) {
            c.setAutoCommit(true);                                         // every statement is its own transaction, so pg_stat_activity is read fresh each time
            long self = scalar(c, "SELECT pg_backend_pid()");
            before = counters(c);
            ready.countDown();
            try { pidKnown.await(); } catch (InterruptedException e) { Thread.currentThread().interrupt(); return; }
            long started = System.nanoTime();
            while (!stop) {
                sample(c, self, (System.nanoTime() - started) / 1_000_000);
                try { Thread.sleep(intervalMs); } catch (InterruptedException e) { Thread.currentThread().interrupt(); break; }
            }
            after = counters(c);
        } catch (Exception e) {
            LOG.warn("Activity monitor stopped: {}", e.toString());
            problems.add("monitor connection: " + firstLine(e));
        } finally {
            ready.countDown();
        }
    }

    private void sample(Connection c, long self, long atMs) {
        try {
            List<Process> processes = new ArrayList<>();
            List<Long> blocked = new ArrayList<>();
            try (PreparedStatement ps = c.prepareStatement(
                "SELECT a.pid, a.leader_pid, a.state, a.wait_event_type, a.wait_event, a.backend_type, array_to_string(pg_blocking_pids(a.pid), ',') "
                    + "FROM pg_stat_activity a WHERE a.pid = ? OR a.leader_pid = ?")) {
                ps.setLong(1, pid); ps.setLong(2, pid);
                try (ResultSet rs = ps.executeQuery()) {
                    while (rs.next()) {
                        boolean leader = rs.getLong(1) == pid;
                        processes.add(new Process(leader ? "leader" : "worker", rs.getString(3), rs.getString(4), rs.getString(5)));
                        String b = rs.getString(7);
                        if (b != null && !b.isBlank()) for (String s : b.split(",")) blocked.add(Long.parseLong(s.trim()));
                    }
                }
            }
            int sessions = 0, active = 0, lock = 0, hidden = 0;
            try (PreparedStatement ps = c.prepareStatement(
                "SELECT count(1), count(1) FILTER (WHERE state = 'active'), count(1) FILTER (WHERE wait_event_type = 'Lock'), count(1) FILTER (WHERE state IS NULL) "
                    + "FROM pg_stat_activity WHERE datname = current_database() AND backend_type = 'client backend' AND pid <> ? AND pid <> ?")) {
                ps.setLong(1, pid); ps.setLong(2, self);
                try (ResultSet rs = ps.executeQuery()) { if (rs.next()) { sessions = rs.getInt(1); active = rs.getInt(2); lock = rs.getInt(3); hidden = rs.getInt(4); } }
            }
            for (long b : blocked) if (!blockers.containsKey(b)) describe(c, b).ifPresent(x -> blockers.put(b, x));
            ticks.add(new Tick(atMs, processes, sessions, active, lock, hidden, blocked));
        } catch (SQLException e) {
            if (!stop) { LOG.warn("Activity monitor sample failed: {}", e.toString()); problems.add("sample: " + firstLine(e)); stop = true; }
        }
    }

    private Optional<Blocker> describe(Connection c, long blockerPid) {
        try (PreparedStatement ps = c.prepareStatement("SELECT pid, usename, application_name, state, left(query, 200) FROM pg_stat_activity WHERE pid = ?")) {
            ps.setLong(1, blockerPid);
            try (ResultSet rs = ps.executeQuery()) {
                if (rs.next()) return Optional.of(new Blocker(rs.getLong(1), rs.getString(2), rs.getString(3), rs.getString(4), rs.getString(5)));
            }
        } catch (SQLException ignored) { }
        return Optional.of(new Blocker(blockerPid, null, null, null, "(not visible to this account)"));
    }

    private Counters counters(Connection c) {
        try (PreparedStatement ps = c.prepareStatement(
            "SELECT blks_read, blks_hit, temp_files, temp_bytes, deadlocks, xact_commit, xact_rollback FROM pg_stat_database WHERE datname = current_database()");
             ResultSet rs = ps.executeQuery()) {
            if (rs.next()) return new Counters(rs.getLong(1), rs.getLong(2), rs.getLong(3), rs.getLong(4), rs.getLong(5), rs.getLong(6), rs.getLong(7));
        } catch (SQLException e) { problems.add("database counters: " + firstLine(e)); }
        return null;
    }

    private static long scalar(Connection c, String sql) throws SQLException {
        try (PreparedStatement ps = c.prepareStatement(sql); ResultSet rs = ps.executeQuery()) { rs.next(); return rs.getLong(1); }
    }

    private static String firstLine(Exception e) {
        String m = String.valueOf(e.getMessage());
        int nl = m.indexOf('\n');
        return nl < 0 ? m : m.substring(0, nl);
    }
}
