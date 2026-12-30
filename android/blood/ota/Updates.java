package blood.ota;

import android.app.Activity;
import android.content.Context;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.util.Base64;
import android.util.Log;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileNotFoundException;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.security.KeyFactory;
import java.security.MessageDigest;
import java.security.Signature;
import java.security.spec.X509EncodedKeySpec;
import java.util.Properties;

/**
 * Over-the-air updates for an Android app whose Blood code is one shared library. An update is a newer,
 * signed copy of that library, loaded the next time the process starts. An update that keeps dying before
 * it proves healthy is dropped for the library inside the APK.
 *
 * <p>Call {@link #load} instead of System.loadLibrary, and {@link #onStart} and {@link #onStop} from every
 * activity. All calls belong on the main thread. Settings come from assets/ota.properties, which ota.sh writes.
 */
public final class Updates {
    private static final String TAG = "BloodOta";
    private static final String TARGET = "android-arm64";
    private static final String BUILD = "build", STARTS = "starts", BAD = "bad";
    private static final int MAX_STARTS = 2, MAX_BYTES = 64 << 20;
    private static final long CHECK_EVERY_MS = 60 * 60 * 1000, HEALTHY_AFTER_MS = 5000, RESTART_AFTER_MS = 1000;

    private static final Handler main = new Handler(Looper.getMainLooper());
    private static final Runnable restart = () -> System.exit(0);
    private static Runnable healthy = () -> {};
    private static boolean loaded;
    private static int visible;
    private static String url = "", key = "";
    private static long running;
    private static long lastCheck = -CHECK_EVERY_MS;
    /** A newer library is stored and waits for the process to restart. */
    private static volatile boolean ready;

    private Updates() {}

    /** Loads the newest good build of lib{@code library}.so. Call before creating the BloodView. */
    public static void load(Context context, String library) {
        if (loaded) return;
        loaded = true;
        Context app = context.getApplicationContext();
        healthy = () -> healthy(app);
        if (configure(app) && loadUpdate(app)) return;
        System.loadLibrary(library);
    }

    /** Call from Activity.onStart, after {@link #load}. */
    public static void onStart(Activity activity) {
        visible++;
        main.removeCallbacks(restart);
        main.removeCallbacks(healthy);
        main.postDelayed(healthy, HEALTHY_AFTER_MS);
        check(activity.getApplicationContext());
    }

    /** Call from Activity.onStop. */
    public static void onStop(Activity activity) {
        if (--visible > 0) return;
        main.removeCallbacks(healthy);
        healthy.run();
        // Out of sight with an update waiting: leave, so the next open starts the new version.
        if (ready) main.postDelayed(restart, RESTART_AFTER_MS);
    }

    /** Reads assets/ota.properties. Without it, updates are off. */
    private static boolean configure(Context context) {
        Properties settings = new Properties();
        try (InputStream in = context.getAssets().open("ota.properties")) {
            settings.load(in);
            running = Long.parseLong(settings.getProperty("build", ""));
        } catch (FileNotFoundException e) {
            return false;
        } catch (IOException | IllegalArgumentException e) {
            Log.e(TAG, "assets/ota.properties is not usable, updates are off", e);
            return false;
        }
        url = settings.getProperty("url", "").trim();
        key = settings.getProperty("key", "").trim();
        return true;
    }

    private static boolean loadUpdate(Context context) {
        SharedPreferences state = state(context);
        long build = state.getLong(BUILD, 0);
        // A newer APK contains newer code than the stored update.
        if (build > running && file(context, build).exists()) {
            int starts = state.getInt(STARTS, 0);
            if (starts < MAX_STARTS) {
                // On disk before loading, because a native crash gives no second chance to write it.
                state.edit().putInt(STARTS, starts + 1).commit();
                try {
                    System.load(file(context, build).getPath());
                    running = build;
                    clear(context, build);
                    Log.i(TAG, "running update " + build);
                    return true;
                } catch (UnsatisfiedLinkError e) {
                    Log.w(TAG, "update " + build + " does not load", e);
                }
            }
            Log.w(TAG, "dropping update " + build);
            state.edit().putLong(BAD, build).remove(BUILD).remove(STARTS).commit();
        }
        clear(context, 0);
        return false;
    }

    /** The running library works, so stop counting its starts. */
    private static void healthy(Context context) {
        SharedPreferences state = state(context);
        if (state.getLong(BUILD, 0) == running && state.getInt(STARTS, 0) != 0) state.edit().remove(STARTS).apply();
    }

    /** Looks for an update in the background, at most once an hour. */
    private static void check(Context context) {
        long now = SystemClock.elapsedRealtime();
        if (url.isEmpty() || ready || now - lastCheck < CHECK_EVERY_MS) return;
        lastCheck = now;
        new Thread(() -> {
            try {
                fetch(context);
            } catch (IOException | GeneralSecurityException | PackageManager.NameNotFoundException | RuntimeException e) {
                // Offline or a bad server: keep running what we have.
                Log.w(TAG, "no update: " + e);
            }
        }, "blood-ota").start();
    }

    /**
     * android-arm64.txt holds seven lines: "blood-ota-1", target, package, versionCode, build, SHA-256 of the
     * library, and a signature of the first six.
     */
    private static void fetch(Context context)
            throws IOException, GeneralSecurityException, PackageManager.NameNotFoundException {
        String[] lines = new String(get(TARGET + ".txt", 4096), StandardCharsets.UTF_8).split("\n");
        if (lines.length < 7) throw new IOException(TARGET + ".txt is incomplete");
        Signature check = Signature.getInstance("SHA256withECDSA");
        check.initVerify(KeyFactory.getInstance("EC").generatePublic(
                new X509EncodedKeySpec(Base64.decode(key, Base64.DEFAULT))));
        for (int i = 0; i < 6; i++) check.update((lines[i] + "\n").getBytes(StandardCharsets.UTF_8));
        if (!check.verify(Base64.decode(lines[6], Base64.DEFAULT))) throw new GeneralSecurityException("wrong signature");

        // The library and the Java around it must come from the same APK version.
        String name = context.getPackageName();
        long apk = context.getPackageManager().getPackageInfo(name, 0).getLongVersionCode();
        long build = Long.parseLong(lines[4]);
        SharedPreferences state = state(context);
        if (!lines[0].equals("blood-ota-1") || !lines[1].equals(TARGET) || !lines[2].equals(name)
                || Long.parseLong(lines[3]) != apk
                || build <= running || build == state.getLong(BAD, 0)) return;

        byte[] library = get(TARGET + "-" + build + ".so", MAX_BYTES);
        if (!hex(MessageDigest.getInstance("SHA-256").digest(library)).equals(lines[5])) {
            throw new GeneralSecurityException("wrong hash");
        }
        File part = new File(folder(context), "part");
        part.delete();
        try (FileOutputStream out = new FileOutputStream(part)) {
            out.write(library);
            out.getFD().sync();
        }
        // Newer Android versions only load code that the app cannot write to.
        if (!part.setReadOnly() || !part.renameTo(file(context, build))) throw new IOException("cannot store the update");
        if (!state.edit().putLong(BUILD, build).remove(STARTS).commit()) throw new IOException("cannot record the update");
        ready = true;
        Log.i(TAG, "update " + build + " is ready");
    }

    private static byte[] get(String name, int limit) throws IOException {
        HttpURLConnection link = (HttpURLConnection) new URL(url + "/" + name).openConnection();
        link.setConnectTimeout(10_000);
        link.setReadTimeout(20_000);
        link.setUseCaches(false);
        try (InputStream in = link.getInputStream()) {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] block = new byte[16384];
            for (int n; (n = in.read(block)) > 0; ) {
                out.write(block, 0, n);
                if (out.size() > limit) throw new IOException(name + " is too big");
            }
            return out.toByteArray();
        } finally {
            link.disconnect();
        }
    }

    private static String hex(byte[] bytes) {
        StringBuilder text = new StringBuilder();
        for (byte b : bytes) text.append(String.format("%02x", b));
        return text.toString();
    }

    /** Removes every stored library except `keep`. */
    private static void clear(Context context, long keep) {
        File[] old = folder(context).listFiles();
        if (old != null) for (File f : old) if (!f.equals(file(context, keep))) f.delete();
    }

    private static SharedPreferences state(Context context) {
        return context.getSharedPreferences("blood-ota", Context.MODE_PRIVATE);
    }

    private static File file(Context context, long build) { return new File(folder(context), "update-" + build + ".so"); }

    private static File folder(Context context) {
        File folder = new File(context.getNoBackupFilesDir(), "blood-ota");
        folder.mkdirs();
        return folder;
    }
}
