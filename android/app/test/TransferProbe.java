package jp.jimaku.mobile;

import android.app.*;
import android.os.Bundle;
import java.io.*;
import java.nio.file.Files;

public class TransferProbe extends Instrumentation {
    boolean timing, preview, recovery;

    private void checkRecovery(File root) throws Exception {
        ByteArrayOutputStream notes=new ByteArrayOutputStream();
        ByteArrayOutputStream finals=new ByteArrayOutputStream();
        Review review=new Review(notes,Meeting.live);
        jimaku.cleanup.JapaneseCleanup cleanup;
        try (InputStream in=getTargetContext().getAssets().open("ja-cleanup.json")) {
            cleanup=new jimaku.cleanup.JapaneseCleanup(new org.json.JSONObject(
                    new String(in.readAllBytes(),"UTF-8")),new org.json.JSONObject());
        }
        for (String events:new String[]{
            "[{type:'partial',open:[{start:1,end:5,text:'前半。後半。'}]}]",
            "[{type:'commit',words:[{start:1,end:2,text:'前半。'}]},{type:'partial',open:[]}]",
            "[{type:'partial',open:[{start:6,end:7,text:'短い返答'}]}]",
            "[{type:'partial',open:[{start:8,end:10,text:'次の候補'}]}]",
            "[{type:'commit',words:[{start:8,end:10,text:'次の発話'}]}]",
            "[{type:'partial',open:[{start:11,end:12,text:'最後の候補'}]}]"
        }) Meeting.live.apply(new org.json.JSONArray(events),cleanup,finals,20,review);
        Meeting.live.finish(review);
        if (Meeting.live.rows.size()!=2 || Meeting.live.candidates.size()!=3
                || !Meeting.live.candidates.get(0).equals("00:22\n後半。")
                || !Meeting.live.candidates.get(1).contains("短い返答")
                || !Meeting.live.candidates.get(2).contains("最後の候補")
                || finals.toString().contains("後半") || notes.toString().contains("次の候補"))
            throw new AssertionError("candidate isolation");
        Files.write(new File(root,"transcript.jsonl").toPath(),finals.toByteArray());
        Files.write(new File(root,Review.FILE).toPath(),notes.toByteArray());
        if (!History.read(root).toString().trim().equals(String.join("\n\n",Meeting.live.rows)))
            throw new AssertionError("history order");
    }
    private static boolean ink(CharSequence s, int i) {
        return s instanceof android.text.Spanned && ((android.text.Spanned)s)
                .getSpans(i,i+1,android.text.style.ForegroundColorSpan.class).length>0;
    }

    private static void checkAudio(File root) throws IOException {
        File file=new File(root,"probe.pcm");
        byte[] pcm={1,2,3,4};
        Files.write(file.toPath(),pcm);
        try (Player input=new Player(file)) {
            byte[] block=new byte[50];
            if (input.getSize()!=48 || input.readAt(0,block,0,50)!=48
                    || !new String(block,0,4,"US-ASCII").equals("RIFF")
                    || block[40]!=4 || block[44]!=1 || block[47]!=4
                    || input.readAt(48,block,0,1)!=-1)
                throw new AssertionError("WAV framing");
            if (input.readAt(42,block,2,6)!=6 || block[4]!=1 || block[7]!=4
                    || input.readAt(46,block,0,2)!=2 || block[0]!=3)
                throw new AssertionError("seek across header");
        } finally { file.delete(); }
    }

    private static void checkTurns() throws Exception {
        TurnLayout layout=TurnLayout.read(new org.json.JSONObject(
                "{start:0,end:8,turns:[{speaker:1,start:0},{speaker:2,start:4}]}"));
        CharSequence draft=Preview.nano("確認です．了解です．",8);
        TurnText row=new TurnText(layout,"00:00",draft,1);
        String expected="確認です．\n\n○  話者 B    00:04\n了解です．";
        int second=expected.indexOf("了解");
        if (!row.continuation || row.last!=2 || !row.text.toString().equals(expected)
                || !ink(row.text,0) || !ink(row.text,second) || ink(row.text,second+3))
            throw new AssertionError("turn boundaries or draft ink");
        TurnText late=new TurnText(layout,"00:00",draft,1,true);
        if (late.continuation || !late.text.toString().equals("00:00\n"+expected))
            throw new AssertionError("late match removed the clock");
    }

    private static void checkPreview() throws Exception {
        checkTurns();
        CharSequence first = Preview.update("", "明日会議の予定");
        CharSequence second = Preview.update(first, first.toString());
        CharSequence third = Preview.update(second,"来週会議の予定です");
        if (ink(first,0) || !ink(second,0) || ink(third,0) || !ink(third,2)
                || ink(third,third.length()-1) || Preview.update(third,"").length()!=0)
            throw new AssertionError("unstable rendering");
        ByteArrayOutputStream bytes = new ByteArrayOutputStream();
        org.json.JSONArray event = new org.json.JSONArray(
                "[{type:'partial',open:[{text:'明日'}],tail:[{text:'会議'}]}]");
        Meeting.live.apply(event,null,bytes,0,new Review(bytes,Meeting.live));
        Meeting.live.apply(event,null,bytes,0,new Review(bytes,Meeting.live));
        if (!ink(Meeting.live.draft,0) || bytes.size()!=0 || !Meeting.live.rows.isEmpty())
            throw new AssertionError("preview leaked");
        Meeting.live.draft="";
        byte[] loud = new byte[2560], quiet = new byte[2560];
        java.util.Arrays.fill(loud,(byte)4);
        Pause idle = new Pause();
        for (int i=0;i<400;i++) {
            if (idle.observe(quiet,quiet.length,false)) throw new AssertionError("idle cut");
        }
        if (idle.observe(loud,loud.length,true)) throw new AssertionError("first word cut");
        for (int[] test:new int[][]{{170,5},{223,2},{274,1},{313,0}}) {
            Pause p = new Pause();
            for (int i=1;i<=test[0]+test[1];i++) {
                boolean cut=p.observe(i<=test[0]?loud:quiet,loud.length,true);
                if (cut!=(i==test[0]+test[1])) throw new AssertionError("cut at "+i);
            }
        }
    }
    public void onCreate(Bundle args) { recovery=args.containsKey("recovery"); preview=args.containsKey("preview"); timing=args.containsKey("timing"); start(); }

    private void measure(File root, Bundle report) throws Exception {
        byte[] pcm;
        try (InputStream in=getTargetContext().getAssets().open("test.pcm")) { pcm=in.readAllBytes(); }
        File input=new File(root,"replay.pcm");
        Meeting m=new Meeting();
        Meeting.live.reset();
        long[] first={-1};
        try (FileOutputStream audio=new FileOutputStream(input)) {
            Thread feed=new Thread(()->{
                try {
                    long start=android.os.SystemClock.elapsedRealtime();
                    for (int i=0;i<pcm.length;i+=2560) {
                        Thread.sleep(Math.max(0,start+i/32+80-android.os.SystemClock.elapsedRealtime()));
                        audio.write(pcm,i,Math.min(2560,pcm.length-i));
                        synchronized (Meeting.live) {
                            if (first[0]<0 && !Meeting.live.rows.isEmpty())
                                first[0]=android.os.SystemClock.elapsedRealtime()-start;
                        }
                    }
                } catch (Exception e) { throw new RuntimeException(e); }
                finally { m.done=true; }
            });
            feed.start();
            Meeting.recognize(getTargetContext(),input,root,m);
            feed.join();
        }
        report.putString("nano",first[0]+" ms "+Meeting.live.rows);
        if (Meeting.live.rows.isEmpty()) throw new AssertionError();
    }
    public void onStart() {
        Bundle report = new Bundle();
        File root = getTargetContext().getCacheDir();
        File old = new File(root,"meeting-1700000000000");
        File newer = new File(root,"meeting-1700000000100");
        int code=Activity.RESULT_CANCELED;
        try {
            if (recovery) {
                checkPreview();
                checkRecovery(root);
                checkAudio(root);
                code=Activity.RESULT_OK;
                return;
            }
            if (preview) {
                checkPreview();
                measure(root,report);
                code=Activity.RESULT_OK;
                return;
            }
            if (timing) {
                measure(root,report);
                code=Activity.RESULT_OK;
                return;
            }
            for (File dir : new File[]{old,newer}) {
                dir.mkdirs();
                Files.write(new File(dir,"audio.pcm").toPath(),new byte[320000]);
                Files.writeString(new File(dir,"transcript.jsonl").toPath(),
                    "{\"start\":0.5,\"end\":2,\"source\":\"えっと、明日。\",\"text\":\"明日．\",\"version\":1,\"rules\":[\"filler\"]}\n");
            }
            if (!History.list(root,null)[0].equals(newer) || History.list(root,newer).length!=1
                    || !History.read(old).toString().contains("明日．")) throw new AssertionError();
            History.transfer(old);
            code=Activity.RESULT_OK;
        } catch (Throwable e) { report.putString("failure",android.util.Log.getStackTraceString(e)); }
        finally { finish(code,report); }
    }
}
