package jp.jimaku.mobile;

import android.app.Application;
import android.os.SystemClock;
import java.io.File;
import java.io.RandomAccessFile;

/** Emulator-only input. Reopen at each block so early stops never leave a file open. */
public final class ReplayApp extends Application {
    private long started;
    @Override public void onCreate() {
        super.onCreate();
        registerActivityLifecycleCallbacks(new ActivityLifecycleCallbacks() {
            public void onActivityCreated(android.app.Activity a,android.os.Bundle b) {}
            public void onActivityPostCreated(android.app.Activity a,android.os.Bundle b) {
                if (!(a instanceof Main)) return;
                Main main=(Main)a;
                ReplayTrace trace=new ReplayTrace();
                main.page.getViewTreeObserver().addOnPreDrawListener(() -> { trace.frame(main); return true; });
            }
            public void onActivityStarted(android.app.Activity a) {}
            public void onActivityResumed(android.app.Activity a) {}
            public void onActivityPaused(android.app.Activity a) {}
            public void onActivityStopped(android.app.Activity a) {}
            public void onActivitySaveInstanceState(android.app.Activity a,android.os.Bundle b) {}
            public void onActivityDestroyed(android.app.Activity a) {}
        });
        Meeting.inputServiceType=android.content.pm.ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC;
        File input = new File(getFilesDir(), "replay.pcm");
        Meeting.testSource = block -> {
            long pos = Meeting.bytes;
            if (pos == 0 || SystemClock.elapsedRealtime()-started-pos/32>200)
                started = SystemClock.elapsedRealtime()-pos/32;
            try (RandomAccessFile file = new RandomAccessFile(input,"r")) {
                int n = (int)Math.min(block.length,file.length()-pos);
                if (n <= 0 || n%2 != 0) throw new java.io.IOException("Invalid PCM16 input");
                file.seek(pos);
                file.readFully(block,0,n);
                SystemClock.sleep(Math.max(0,started+(pos+n)/32-SystemClock.elapsedRealtime()));
                if (pos+n == file.length()) Meeting.stopping = true;
                return n;
            }
        };
    }
}
