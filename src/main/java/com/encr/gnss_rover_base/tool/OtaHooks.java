package com.encr.gnss_rover_base.tool;

import com.encr.gnss_rover_base.ftp.FTPUploaderThread;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.nio.file.StandardCopyOption;
import java.util.List;

/**
 * Small hooks for the OTA updater (/opt/gnss-update/gnss-updater, runs as root).
 * Every method is fail-safe: any error is logged and ignored, so the normal
 * program can never be blocked or broken by these hooks.
 *
 *  /dev/shm/gnss_heartbeat   written every 30 s  -> updater health check
 *  /dev/shm/gnss_safe_point  written after an upload pass / before burst sleep
 *                            -> updater installs only right after this
 *  /run/gnss-update/status   written by the updater (state=...)
 */
public final class OtaHooks {

    private static final Path HEARTBEAT = Paths.get("/dev/shm/gnss_heartbeat");
    private static final Path SAFE_POINT = Paths.get("/dev/shm/gnss_safe_point");
    private static final Path STATUS = Paths.get("/run/gnss-update/status");
    private static final long MAX_SLEEP_HOLD_MS = 10L * 60 * 1000;   // never delay sleep more than 10 min
    private static final long MAX_UPLOAD_WAIT_MS = 3L * 60 * 1000;

    private OtaHooks() {
    }

    private static void writeNow(Path p) {
        try {
            Path tmp = p.resolveSibling(p.getFileName() + ".tmp");
            Files.write(tmp, String.valueOf(System.currentTimeMillis() / 1000).getBytes(StandardCharsets.US_ASCII));
            Files.move(tmp, p, StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE);
        } catch (Exception e) {
            // ignore - OTA hook must never disturb the program
        }
    }

    /** Daemon thread: heartbeat every 30 s. */
    public static void startHeartbeat() {
        try {
            Thread t = new Thread(() -> {
                while (true) {
                    writeNow(HEARTBEAT);
                    try {
                        Thread.sleep(30_000);
                    } catch (InterruptedException e) {
                        return;
                    }
                }
            }, "ota-heartbeat");
            t.setDaemon(true);
            t.start();
        } catch (Exception e) {
            System.out.println("OTA heartbeat not started: " + e.getMessage());
        }
    }

    /** Called when an FTP upload pass has finished. */
    public static void markSafePoint() {
        writeNow(SAFE_POINT);
    }

    private static String updaterState() {
        try {
            if (!Files.exists(STATUS)) {
                return "";
            }
            List<String> lines = Files.readAllLines(STATUS, StandardCharsets.US_ASCII);
            for (String l : lines) {
                if (l.startsWith("state=")) {
                    return l.substring(6).trim();
                }
            }
        } catch (IOException e) {
            // ignore
        }
        return "";
    }

    private static boolean updaterBusy() {
        String s = updaterState();
        // only states where the updater process is actively working
        // (STAGED alone = nothing running -> do not hold sleep)
        return s.startsWith("CHECKING") || s.startsWith("WAITING")
                || s.startsWith("INSTALLING") || s.startsWith("CONFIRMING");
    }

    /**
     * Burst mode, just before SETALARM: let a running upload finish, mark the
     * safe point, and give the updater time to install (max 10 min in total).
     */
    public static void holdSleepForUpdate() {
        try {
            long start = System.currentTimeMillis();
            while (FTPUploaderThread.isUploading()
                    && System.currentTimeMillis() - start < MAX_UPLOAD_WAIT_MS) {
                Thread.sleep(2000);
            }
            markSafePoint();
            if (!updaterBusy()) {
                return;
            }
            System.out.println("OTA: update in progress (" + updaterState() + ") - holding sleep (max 10 min)");
            while (updaterBusy() && System.currentTimeMillis() - start < MAX_SLEEP_HOLD_MS) {
                markSafePoint();          // keep it fresh: updater may stage after our first mark
                Thread.sleep(5000);
            }
            System.out.println("OTA: sleep hold finished, updater state=" + updaterState());
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        } catch (Exception e) {
            System.out.println("OTA hold ignored: " + e.getMessage());
        }
    }
}
