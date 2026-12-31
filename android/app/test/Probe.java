package jp.jimaku.mobile;

import android.app.*;
import android.content.*;
import android.os.*;
import java.io.*;
import java.nio.file.*;
import java.util.*;
import org.json.*;
import jimaku.cleanup.JapaneseCleanup;

public class Probe extends Instrumentation {
    boolean mic;
    public void onCreate(Bundle args) {
        mic = "capped".equals(args.getString("mic"));
        start();
    }
    public void onStart() {
        Bundle report = new Bundle();
        int result = Activity.RESULT_CANCELED;
        Context ctx = getTargetContext();
        File dir = new File(ctx.getCacheDir(),"probe");
        File input = new File(dir,"sample.pcm");
        File log = new File(dir,"transcript.jsonl");
        try {
            dir.mkdirs();
            try (InputStream in = ctx.getAssets().open("test.pcm")) {
                Files.copy(in,input.toPath(),StandardCopyOption.REPLACE_EXISTING);
            }
            Meeting.recognize(ctx,input,dir,null);
            List<String> rows = Files.readAllLines(log.toPath());
            StringBuilder text = new StringBuilder();
            for (String row: rows) {
                JSONObject json = new JSONObject(row);
                if (!json.has("source") || !json.has("rules")) throw new AssertionError();
                text.append(json.getString("text"));
            }
            report.putString("synthetic", text.toString());
            if (text.length()<5 || Meeting.live.rows.isEmpty()) throw new AssertionError("empty");
            try (InputStream rules = ctx.getAssets().open("ja-cleanup.json")) {
                JapaneseCleanup cleanup = new JapaneseCleanup(new JSONObject(new String(rules.readAllBytes(),"UTF-8")),new JSONObject());
                if (!cleanup.apply("えっと、明日。").text.startsWith("明日")) throw new AssertionError("cleanup");
            }
            Main main = (Main)startActivitySync(new Intent(ctx,Main.class).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
            runOnMainSync(() -> {
                main.mount(main.livePanel);
                for (int i=0;i<36;i++) Meeting.live.rows.add("00:01\n会議の発言です");
                main.refresh();
            });
            waitForIdleSync();
            runOnMainSync(() -> {
                report.putString("layout",main.scroll.getHeight()+"/"+main.page.getHeight()+" "+main.hasWindowFocus());
                if (main.page.getHeight()<=main.scroll.getHeight()) {
                    int mode = android.view.View.MeasureSpec.EXACTLY;
                    main.scroll.measure(mode|1080, mode|1600);
                    main.scroll.layout(0,0,1080,1600);
                }
                main.scroll.scrollTo(0,main.page.getHeight());
                main.dragging=true;
                main.scroll.scrollTo(0,100); main.dragging=false;
                Meeting.live.rows.add("00:02\n次の発言");
                main.refresh();
            });
            waitForIdleSync();
            int[] y = new int[2];
            runOnMainSync(() -> {
                y[0]=main.scroll.getScrollY();
                main.latest.performClick();
            });
            waitForIdleSync();
            runOnMainSync(() -> { y[1]=main.scroll.getScrollY(); });
            report.putString("scroll", Arrays.toString(y));
            if (y[0]!=100 || y[1]<=100) throw new AssertionError("scroll");
            if (ctx.checkSelfPermission(android.Manifest.permission.RECORD_AUDIO)==0) {
                byte[] sample=Files.readAllBytes(input.toPath());
                if (mic) Meeting.testLimitMs=5000;
                else Meeting.testSource = b -> {
                    Thread.sleep(80);
                    int n = Math.min(b.length, sample.length-(int)Meeting.bytes);
                    if (n>0) System.arraycopy(sample,(int)Meeting.bytes,b,0,n);
                    return n;
                };
                if (Meeting.active) throw new AssertionError("not ready");
                File previous = Meeting.folder;
                try {
                    runOnMainSync(() -> main.begin(null));
                    long until=SystemClock.elapsedRealtime()+12000;
                    while (Meeting.folder==previous && SystemClock.elapsedRealtime()<until) Thread.sleep(10);
                    if (!mic) {
                        while (Meeting.bytes<sample.length && SystemClock.elapsedRealtime()<until) Thread.sleep(10);
                        if (Meeting.active) runOnMainSync(() -> main.action.performClick());
                    }
                    long deadline=SystemClock.elapsedRealtime()+20000;
                    while (Meeting.active && SystemClock.elapsedRealtime()<deadline) Thread.sleep(50);
                    if (Meeting.active || previous==Meeting.folder) throw new AssertionError("service");
                    long size = new File(Meeting.folder,"audio.pcm").length();
                    report.putString(mic ? "mic" : "replay",size+" bytes "+Meeting.status);
                    if (!"保存済み".equals(Meeting.status)) throw new AssertionError("save");
                    if (mic ? (size<120000 || size>160000) : (size!=sample.length || Meeting.live.rows.isEmpty()))
                        throw new AssertionError("capture");
                } finally {
                    Meeting.stopping=true;

                    if (Meeting.folder!=null && Meeting.folder!=previous) {
                        new File(Meeting.folder,"audio.pcm").delete();
                        new File(Meeting.folder,"transcript.jsonl").delete();
                        report.putString("deleted",String.valueOf(Meeting.folder.delete()));
                    }
                }
            }
            runOnMainSync(main::finish);
            result=Activity.RESULT_OK;
        } catch (Throwable e) {
            report.putString("failure",android.util.Log.getStackTraceString(e));
        } finally {
            input.delete();
            log.delete();
            dir.delete();
            finish(result,report);
        }
    }
}
