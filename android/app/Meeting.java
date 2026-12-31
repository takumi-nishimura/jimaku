package jp.jimaku.mobile;

import android.app.*;
import android.content.*;
import android.media.*;
import android.media.projection.*;
import static android.content.pm.ServiceInfo.*;
import android.os.*;
import org.json.*;
import java.io.*;
import java.nio.file.*;
import java.util.*;
import jimaku.cleanup.JapaneseCleanup;
import static java.nio.charset.StandardCharsets.UTF_8;

public class Meeting extends Service {

    static volatile boolean active, stopping, paused;
    static volatile String status = "待機中";
    static final Transcript live = new Transcript(Preview::update);
    static volatile long bytes;
    static volatile float level;
    static volatile File folder;
    volatile boolean done;
    private volatile boolean failed;
    interface Source { int read(byte[] block) throws Exception; }
    static Source testSource;
    static int inputServiceType=FOREGROUND_SERVICE_TYPE_MICROPHONE;
    static int testLimitMs;
    static final String PLAYBACK_GRANT="jp.jimaku.mobile.PLAYBACK_GRANT";
    private MediaProjection projection;
    private final MediaProjection.Callback revoked=new MediaProjection.Callback() {
        @Override public void onStop() { if (projection!=null) stopping=true; }
    };

    private void endProjection() {
        MediaProjection current=projection;
        projection=null;
        if (current!=null) {
            current.unregisterCallback(revoked);
            current.stop();
        }
    }
    @Override public void onDestroy() {
        stopping = true;
        endProjection();
        super.onDestroy();
    }

    public IBinder onBind(Intent intent) { return null; }

    public int onStartCommand(Intent intent, int flags, int id) {
        if (active) return START_NOT_STICKY;
        NotificationManager manager = getSystemService(NotificationManager.class);
        manager.createNotificationChannel(new NotificationChannel("record", "会議録音", NotificationManager.IMPORTANCE_LOW));
        PendingIntent show = PendingIntent.getActivity(this, 0, new Intent(this, Main.class),
                PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
        boolean playback=intent.hasExtra(PLAYBACK_GRANT);
        int type=playback ? FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION : inputServiceType;
        Notification notification=new Notification.Builder(this,"record")
                .setContentTitle(playback ? "jimaku ・ 端末内音声" : "jimaku ・ 録音中")
                .setContentText("タップして文字起こしを開く").setContentIntent(show)
                .setSmallIcon(android.R.drawable.ic_btn_speak_now).setOngoing(true).build();
        try {
            startForeground(1,notification,type);
            if (playback) {
                Intent grant=intent.getParcelableExtra(PLAYBACK_GRANT,Intent.class);
                if (grant==null) throw new SecurityException();
                projection=getSystemService(MediaProjectionManager.class)
                        .getMediaProjection(Activity.RESULT_OK,grant);
                if (projection==null) throw new SecurityException();
                projection.registerCallback(revoked,new Handler(getMainLooper()));
            }
        } catch (RuntimeException denied) {
            endProjection();
            status="録音開始エラー";
            stopForeground(STOP_FOREGROUND_REMOVE);
            stopSelf();
            return START_NOT_STICKY;
        }
        paused = stopping = done = failed = false;
        active = true;
        level=0; bytes = 0;
        live.reset();
        status = "準備中";
        folder = new File(getFilesDir(), "meeting-" + System.currentTimeMillis());
        android.content.SharedPreferences prefs=getSharedPreferences("library",0);
        prefs.edit().putString(folder.getName()+".language",prefs.getString("language","auto")).apply();
        MediaProjection session=projection;
        new Thread(() -> runMeeting(session), "meeting").start();
        return START_NOT_STICKY;
    }

    private void runMeeting(MediaProjection session) {
        PowerManager.WakeLock lock = getSystemService(PowerManager.class)
                .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "jimaku:record");
        Thread capture = null;
        try {
            lock.acquire();
            if (!folder.mkdir()) throw new IOException();
            File audio = new File(folder,"audio.pcm");
            if (!audio.createNewFile()) throw new IOException();
            capture = new Thread(() -> record(audio,session), "capture");
            capture.start();
            recognize(this, audio, folder, this);
        } catch (Exception | LinkageError e) {
            android.util.Log.e("Jimaku","Meeting failed",e);
            failed = true;
            stopping = true;
        } finally {
            try { if (capture != null) capture.join(); }
            catch (InterruptedException e) { failed = true; }
            if (lock.isHeld()) lock.release();
            live.draft = "";
            status = failed ? "録音・認識エラー" : "保存済み";
            new Handler(getMainLooper()).post(() -> {
                endProjection();
                active = false;
                stopForeground(STOP_FOREGROUND_REMOVE);
                stopSelf();
            });
        }
    }

    private static AudioRecord recorder(MediaProjection session) {
        int channel=AudioFormat.CHANNEL_IN_MONO, format=AudioFormat.ENCODING_PCM_16BIT;
        int size=Math.max(64000,AudioRecord.getMinBufferSize(16000,channel,format));
        if (session==null)
            return new AudioRecord(MediaRecorder.AudioSource.MIC,16000,channel,format,size);
        AudioPlaybackCaptureConfiguration config=new AudioPlaybackCaptureConfiguration.Builder(session)
                .addMatchingUsage(AudioAttributes.USAGE_MEDIA)
                .addMatchingUsage(AudioAttributes.USAGE_GAME)
                .addMatchingUsage(AudioAttributes.USAGE_UNKNOWN).build();
        return new AudioRecord.Builder().setAudioPlaybackCaptureConfig(config)
                .setAudioFormat(new AudioFormat.Builder().setSampleRate(16000)
                        .setChannelMask(channel).setEncoding(format).build())
                .setBufferSizeInBytes(size).build();
    }

    private void record(File audio,MediaProjection session) {
        AudioRecord mic = null;
        try (FileOutputStream out = new FileOutputStream(audio)) {
            Source source = testSource;
            long deadline = testLimitMs > 0 ? SystemClock.elapsedRealtime()+testLimitMs : Long.MAX_VALUE;
            if (source == null) {
                mic = recorder(session);
                mic.startRecording();
                if (mic.getRecordingState() != AudioRecord.RECORDSTATE_RECORDING) throw new IOException();
                AudioRecord input = mic;
                source = b -> input.read(b,0,b.length,AudioRecord.READ_NON_BLOCKING);
            }
            status = session==null ? "録音中" : "再生音待ち";
            byte[] block = new byte[2560];
            while (!stopping && SystemClock.elapsedRealtime()<deadline) {
                if (paused) {
                    if (mic!=null) mic.stop();
                    while (paused && !stopping && SystemClock.elapsedRealtime()<deadline) Thread.sleep(25);
                    if (stopping || SystemClock.elapsedRealtime()>=deadline) break;
                    if (mic!=null) {
                        mic.startRecording();
                        if (mic.getRecordingState()!=AudioRecord.RECORDSTATE_RECORDING) throw new IOException();
                    }
                    continue;
                }
                int n = source.read(block);
                if (n == 0) { Thread.sleep(10); continue; }
                if (n < 0) throw new IOException();
                if (paused) continue;
                if (testLimitMs>0) n=(int)Math.min(n,32L*testLimitMs-bytes);
                if (n<=0) break;
                if (session!=null && !"端末内録音".equals(status)) {
                    for (int i=1;i<n;i+=2) {
                        int sample=(block[i]<<8)|(block[i-1]&255);
                        if (Math.abs(sample)>32) { status="端末内録音"; break; }
                    }
                }
                level=Wave.peak(block,n);
                out.write(block,0,n);
                bytes += n;
            }
            if (mic != null) {
                if (mic.getRecordingState()==AudioRecord.RECORDSTATE_RECORDING) mic.stop();
                mic.release();
                mic = null;
            }
            out.getFD().sync();
        } catch (Exception e) {
            failed = true;
        } finally {
            if (mic != null) mic.release();
            if (session!=null) new Handler(getMainLooper()).post(this::endProjection);
            stopping = true;
            status = "整形中";
            done = true;
        }
    }

    static void recognize(Context ctx, File audio, File dir, Meeting recorder) throws Exception {
        JapaneseCleanup cleanup;
        File dict = new File(ctx.getFilesDir(),"terms.json");
        try (InputStream rules = ctx.getAssets().open("ja-cleanup.json")) {
            cleanup = new JapaneseCleanup(new JSONObject(new String(rules.readAllBytes(),UTF_8)),
                    dict.exists() ? new JSONObject(new String(Files.readAllBytes(dict.toPath()),UTF_8)) : new JSONObject());
        }
        try (Nano nano = new Nano(ctx,InputLanguage.read(ctx.getSharedPreferences("library",0).getString(dir.getName()+".language","auto")));
             RandomAccessFile input = new RandomAccessFile(audio,"r");
             FileOutputStream out = new FileOutputStream(new File(dir,"transcript.jsonl"))) {
            nano.process(input, out, live, cleanup, () -> recorder==null || recorder.done);
            out.getFD().sync();
        }
    }
}
