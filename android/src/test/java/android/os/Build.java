package android.os;

// The JVM mock SDK reports API 0. Exercise the Android 14 foreground-service path.
public class Build {
    public static final String DEVICE = "test", MODEL = "test", MANUFACTURER = "test";
    public static class VERSION {
        public static final int SDK_INT = 34;
    }
}
