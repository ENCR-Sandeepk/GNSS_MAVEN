package com.encr.gnss_rover_base.pc;

import com.encr.gnss_rover_base.MainController;
import com.encr.gnss_rover_base.controller.TcpClientService;
import com.encr.gnss_rover_base.tool.Constant;
import com.encr.gnss_rover_base.tool.Variable;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.time.LocalDateTime;
import java.time.format.DateTimeFormatter;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicLong;

/**
 * PC (GNSS_NTRIP) mode.
 *
 * The device does no GNSS processing. The GNSS_NTRIP software on a PC connects
 * to this TCP port and is joined 1:1 to the GNSS module through the local
 * serial bridge (Variable.system_ip : Variable.system_port, normally :2000).
 *
 * PC -> module : bytes passed unchanged (commands, RTCM for a rover), except an
 *                NTRIP request ("GET /... \r\n\r\n") while the connection is
 *                still in its text phase: it is NOT passed to the module and
 *                answered here with "ICY 200 OK" (GNSS_NTRIP needs that when the
 *                device is its base station).
 * module -> PC : bytes passed unchanged (NMEA, RTCM, command replies).
 *
 * Status for the web page: gnss/config/pc_link_status.txt (key=value lines).
 */
public final class PcGateway {

    public static final int DEFAULT_PORT = 5000;
    public static final int MIN_PORT = 5000;
    public static final int MAX_PORT = 5099;

    private static final int RETRY_BIND_MS = 30_000;
    private static final int STATUS_EVERY_MS = 3_000;
    private static final int MAX_CLIENTS = 6;
    private static final byte[] NTRIP_OK = "ICY 200 OK\r\n\r\n".getBytes(StandardCharsets.US_ASCII);

    private static final Object LOCK = new Object();
    private static volatile boolean running = false;
    private static volatile int port = DEFAULT_PORT;
    private static volatile String state = "off";          // off | listening | connected | port_busy
    private static ServerSocket server;
    private static Thread acceptThread;
    private static Thread statusThread;

    private static final Map<Socket, Link> LINKS = new ConcurrentHashMap<>();
    private static final AtomicLong bytesToPc = new AtomicLong();
    private static final AtomicLong bytesFromPc = new AtomicLong();
    private static volatile long lastDataSec = 0;
    private static final AtomicBoolean gnsstxBusy = new AtomicBoolean(false);

    private PcGateway() {
    }

    /** Port from the config value, or the default when missing / outside 5000-5099. */
    public static int portFromConfig(String v) {
        try {
            int p = Integer.parseInt(v == null ? "" : v.trim());
            if (p >= MIN_PORT && p <= MAX_PORT) {
                return p;
            }
        } catch (NumberFormatException ignored) {
        }
        return DEFAULT_PORT;
    }

    public static boolean isRunning() {
        return running;
    }

    /** Start (or keep) the gateway on the given port. Same port + already running = no change. */
    public static void start(int newPort) {
        synchronized (LOCK) {
            if (running && newPort == port) {
                log("PC gateway already running on port " + port);
                return;
            }
            stopLocked();
            port = newPort;
            running = true;
            state = "starting";
            bytesToPc.set(0);
            bytesFromPc.set(0);
            lastDataSec = 0;

            acceptThread = new Thread(PcGateway::acceptLoop, "pc-gateway-accept");
            acceptThread.setDaemon(true);
            acceptThread.start();

            statusThread = new Thread(PcGateway::statusLoop, "pc-gateway-status");
            statusThread.setDaemon(true);
            statusThread.start();

            // Enable the GNSS module path on the controller (same rule as base/rover).
            // Runs in its own thread: it waits for the controller and must not block.
            // Only one enable loop at a time (it retries until the controller answers OK).
            if (gnsstxBusy.compareAndSet(false, true)) {
                Thread en = new Thread(() -> {
                    try {
                        TcpClientService.sendCommandUntilOkCount("GNSSTX,\"ENABLE\"", Constant.GNSSTX_ENABLE_OK_COUNT);
                        log("PC mode: GNSSTX enabled");
                    } catch (Throwable t) {
                        log("PC mode: GNSSTX enable failed: " + t);
                    } finally {
                        gnsstxBusy.set(false);
                    }
                }, "pc-gateway-gnsstx");
                en.setDaemon(true);
                en.start();
            }

            TcpClientService.sendStatusCode(Constant.STAT_ACQUIRING);
            log("PC gateway started on port " + port);
        }
    }

    /** Stop the gateway and close every PC connection. Safe to call when not running. */
    public static void stop() {
        synchronized (LOCK) {
            stopLocked();
        }
    }

    private static void stopLocked() {
        if (!running && server == null && LINKS.isEmpty()) {
            return;
        }
        running = false;
        closeQuietly(server);
        server = null;
        for (Link l : LINKS.values()) {
            l.close();
        }
        LINKS.clear();
        if (acceptThread != null) {
            acceptThread.interrupt();
        }
        if (statusThread != null) {
            statusThread.interrupt();
        }
        acceptThread = null;
        statusThread = null;
        state = "off";
        writeStatus();
        log("PC gateway stopped");
    }

    // ------------------------------------------------------------------
    private static void acceptLoop() {
        while (running) {
            ServerSocket ss;
            try {
                ss = new ServerSocket();
                ss.setReuseAddress(true);
                ss.bind(new InetSocketAddress(port));
            } catch (IOException e) {
                state = "port_busy";
                writeStatus();
                log("PC gateway: cannot open port " + port + " (" + e.getMessage() + "), retry in 30 s");
                if (!sleep(RETRY_BIND_MS)) {
                    return;
                }
                continue;
            }
            synchronized (LOCK) {
                if (!running) {
                    closeQuietly(ss);
                    return;
                }
                server = ss;
            }
            state = "listening";
            writeStatus();
            try {
                while (running) {
                    Socket pc = ss.accept();
                    if (LINKS.size() >= MAX_CLIENTS) {
                        log("PC gateway: too many connections, refused " + pc.getRemoteSocketAddress());
                        closeQuietly(pc);
                        continue;
                    }
                    new Link(pc).begin();
                }
            } catch (IOException e) {
                if (running) {
                    log("PC gateway: accept stopped (" + e.getMessage() + "), restarting");
                }
            } finally {
                closeQuietly(ss);
            }
            if (!sleep(1000)) {
                return;
            }
        }
    }

    private static void statusLoop() {
        while (running) {
            if (!"port_busy".equals(state) && !"starting".equals(state)) {
                state = LINKS.isEmpty() ? "listening" : "connected";
            }
            writeStatus();
            int want = LINKS.isEmpty() ? Constant.STAT_ACQUIRING : Constant.STAT_RUNNING_OK;
            if (want != lastStat) {
                lastStat = want;
                TcpClientService.sendStatusCode(want);
            }
            if (!sleep(STATUS_EVERY_MS)) {
                return;
            }
        }
    }
    private static volatile int lastStat = Constant.STAT_ACQUIRING;

    /** gnss/config/pc_link_status.txt, written atomically. No secrets in it. */
    private static synchronized void writeStatus() {
        try {
            StringBuilder c = new StringBuilder();
            for (Link l : LINKS.values()) {
                if (c.length() > 0) {
                    c.append(';');
                }
                c.append(l.ip).append('@').append(l.sinceSec);
            }
            String s = "state=" + state + "\n"
                    + "port=" + port + "\n"
                    + "clients=" + c + "\n"
                    + "bytes_to_pc=" + bytesToPc.get() + "\n"
                    + "bytes_from_pc=" + bytesFromPc.get() + "\n"
                    + "last_data=" + lastDataSec + "\n"
                    + "time=" + (System.currentTimeMillis() / 1000) + "\n";
            Path dir = MainController.getJarDirectory().resolve("gnss").resolve("config");
            Files.createDirectories(dir);
            Path tmp = dir.resolve("pc_link_status.tmp");
            Files.write(tmp, s.getBytes(StandardCharsets.US_ASCII));
            Files.move(tmp, dir.resolve("pc_link_status.txt"),
                    StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE);
        } catch (Throwable t) {
            // status only - never stop the gateway for this
        }
    }

    // ------------------------------------------------------------------
    /** One PC connection joined to one connection to the GNSS module. */
    private static final class Link {

        final Socket pc;
        final String ip;
        final long sinceSec = System.currentTimeMillis() / 1000;
        volatile Socket module;
        volatile boolean closed = false;

        Link(Socket pc) {
            this.pc = pc;
            this.ip = pc.getInetAddress().getHostAddress();
        }

        void begin() {
            LINKS.put(pc, this);
            Thread t = new Thread(this::run, "pc-link-" + ip);
            t.setDaemon(true);
            t.start();
        }

        void run() {
            try {
                pc.setTcpNoDelay(true);
                pc.setKeepAlive(true);
                Socket m = new Socket();
                m.connect(new InetSocketAddress(Variable.system_ip, Variable.system_port), 10_000);
                m.setTcpNoDelay(true);
                module = m;
                log("PC connected: " + ip + " -> GNSS module " + Variable.system_ip + ":" + Variable.system_port);
                state = "connected";
                writeStatus();

                Thread up = new Thread(() -> pumpModuleToPc(m), "pc-link-up-" + ip);
                up.setDaemon(true);
                up.start();
                pumpPcToModule(m);
            } catch (Throwable e) {
                if (!closed) {
                    log("PC link " + ip + " ended: " + e.getMessage());
                }
            } finally {
                close();
            }
        }

        /** module -> PC, unchanged. */
        void pumpModuleToPc(Socket m) {
            byte[] b = new byte[4096];
            try {
                InputStream in = m.getInputStream();
                OutputStream out = pc.getOutputStream();
                int n;
                while (!closed && (n = in.read(b)) > 0) {
                    out.write(b, 0, n);
                    out.flush();
                    bytesToPc.addAndGet(n);
                    lastDataSec = System.currentTimeMillis() / 1000;
                }
            } catch (IOException ignored) {
            } finally {
                close();
            }
        }

        /**
         * PC -> module. While the PC only sends text, an NTRIP request
         * ("GET " ... empty line) is answered here and not passed on.
         * The first non-text byte (e.g. RTCM) ends the text phase:
         * from then on everything is passed unchanged.
         */
        void pumpPcToModule(Socket m) throws IOException {
            InputStream in = pc.getInputStream();
            OutputStream mod = m.getOutputStream();
            OutputStream toPc = pc.getOutputStream();
            byte[] b = new byte[4096];
            boolean textPhase = true;
            boolean lineStart = true;
            boolean inGet = false;
            ByteArrayOutputStream head = new ByteArrayOutputStream();   // first bytes of a line (to spot "GET ")
            ByteArrayOutputStream getLine = new ByteArrayOutputStream(); // current line inside the request
            int n;
            while (!closed && (n = in.read(b)) > 0) {
                bytesFromPc.addAndGet(n);
                if (!textPhase) {
                    mod.write(b, 0, n);
                    mod.flush();
                    continue;
                }
                ByteArrayOutputStream fwd = new ByteArrayOutputStream(n + 8);
                for (int i = 0; i < n; i++) {
                    int c = b[i] & 0xff;
                    if (!textPhase) {
                        fwd.write(c);
                        continue;
                    }
                    boolean text = c == '\r' || c == '\n' || c == '\t' || (c >= 0x20 && c < 0x7f);
                    if (!text && !inGet) {
                        // binary data (RTCM): stop looking for a request
                        textPhase = false;
                        fwd.write(head.toByteArray(), 0, head.size());
                        head.reset();
                        fwd.write(c);
                        continue;
                    }
                    if (inGet) {
                        if (c == '\n') {
                            String line = getLine.toString(StandardCharsets.US_ASCII).trim();
                            getLine.reset();
                            if (line.isEmpty()) {                 // end of the request
                                inGet = false;
                                lineStart = true;
                                toPc.write(NTRIP_OK);
                                toPc.flush();
                                log("PC " + ip + ": NTRIP request answered with ICY 200 OK (device used as base)");
                            }
                        } else if (c != '\r') {
                            if (getLine.size() < 2048) {
                                getLine.write(c);
                            }
                        }
                        continue;
                    }
                    if (lineStart) {
                        head.write(c);
                        byte[] h = head.toByteArray();
                        if (matchesGetPrefix(h)) {
                            if (h.length == 4) {          // "GET " -> request, do not pass on
                                inGet = true;
                                lineStart = false;
                                getLine.reset();
                                head.reset();
                            }
                            continue;                      // keep collecting
                        }
                        // not a request: pass the collected bytes on
                        fwd.write(h, 0, h.length);
                        head.reset();
                        lineStart = (c == '\n');
                        continue;
                    }
                    fwd.write(c);
                    if (c == '\n') {
                        lineStart = true;
                    }
                }
                if (fwd.size() > 0) {
                    mod.write(fwd.toByteArray());
                    mod.flush();
                }
            }
        }

        void close() {
            if (closed) {
                return;
            }
            closed = true;
            closeQuietly(pc);
            closeQuietly(module);
            LINKS.remove(pc);
            if (running && !"port_busy".equals(state)) {
                state = LINKS.isEmpty() ? "listening" : "connected";
            }
            writeStatus();
            log("PC disconnected: " + ip);
        }
    }

    private static boolean matchesGetPrefix(byte[] h) {
        byte[] g = {'G', 'E', 'T', ' '};
        if (h.length > g.length) {
            return false;
        }
        for (int i = 0; i < h.length; i++) {
            if (h[i] != g[i]) {
                return false;
            }
        }
        return true;
    }

    // ------------------------------------------------------------------
    private static boolean sleep(long ms) {
        try {
            Thread.sleep(ms);
            return running;
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            return false;
        }
    }

    private static void closeQuietly(java.io.Closeable c) {
        try {
            if (c != null) {
                c.close();
            }
        } catch (IOException ignored) {
        }
    }

    private static void log(String msg) {
        System.out.println(LocalDateTime.now().format(DateTimeFormatter.ofPattern("HH:mm:ss")) + " [PC] " + msg);
    }
}
