package jp.jimaku.mobile;

import java.io.*;
import java.nio.file.*;
import org.json.*;
import jimaku.cleanup.JapaneseCleanup;
import static java.nio.charset.StandardCharsets.UTF_8;

/** Host JNI entry points with the same names as the service. No device connection. */
final class Meeting {
    static { System.loadLibrary("jimaku"); }
    private static native long open(String model);
    private static native byte[] push(long handle,byte[] block,int size);
    private static native byte[] decodeGap(long handle,byte[] pcm);
    private static native void close(long handle);

    private final Transcript live=new Transcript(Preview::update);
    private final Transcript base=new Transcript(Preview::update);
    private final ByteArrayOutputStream finals=new ByteArrayOutputStream();
    private final Review notes=new Review(OutputStream.nullOutputStream(),live);
    private final Review baseline=new Review(OutputStream.nullOutputStream(),base);
    private final JapaneseCleanup cleanup;
    private final JSONArray frames=new JSONArray();
    private Pause pause=new Pause();
    private double offset,ready;

    Meeting(String path) throws Exception {
        cleanup=new JapaneseCleanup(new JSONObject(Files.readString(Path.of(path))),new JSONObject());
    }

    private JSONObject snapshot(Transcript t) throws Exception {
        JSONObject view=new JSONObject().put("n",t.rows.size()).put("draft",t.draft.toString())
            .put("notes",t.alternatives());
        if(t.draft instanceof SpannedString) view.put("runs",((SpannedString)t.draft).value.runs);
        return view;
    }

    private static JSONArray rows(Transcript t) {
        JSONArray result=new JSONArray();
        for(int i=0;i<t.rows.size();i++) result.put(t.displayRow(i));
        return result;
    }

    private boolean update(RandomAccessFile input,long handle,byte[] block,int n) throws Exception {
        double audio=input.getFilePointer()/32.;
        long start=System.nanoTime();
        byte[] bytes=push(handle,block,n);
        if(bytes==null) throw new IOException("TinyASR push failed");
        JSONArray events=new JSONArray(new String(bytes,UTF_8));
        boolean committed=live.apply(events,cleanup,finals,offset,notes);
        if(n==0) live.finish(notes);
        double ms=(System.nanoTime()-start)/1e6;
        ready=Math.max(ready,audio)+ms;
        if(events.length()>0 || n==0) {
            base.apply(events,cleanup,OutputStream.nullOutputStream(),offset,baseline);
            if(n==0) base.finish(baseline);
            frames.put(new JSONObject().put("audio",Math.round(audio))
                .put("time",150L*(long)Math.ceil(ready/150)).put("ms",Math.round(ms))
                .put("commit",committed).put("live",snapshot(live)).put("base",snapshot(base)));
        }
        if(committed) pause=new Pause();
        return n>0 && pause.observe(block,n,live.draft.length()>0);
    }

    private JSONObject replay(String path) throws Exception {
        try(RandomAccessFile input=new RandomAccessFile(path,"r")){
            byte[] block=new byte[2560];
            while(input.getFilePointer()<input.length()){
                long start=System.nanoTime();
                long handle=open("model");
                if(handle==0) throw new IOException("Cannot load model");
                ready+=(System.nanoTime()-start)/1e6;
                try {
                    notes.recovery=new Recovery(input,pcm -> decodeGap(handle,pcm));
                    while(input.getFilePointer()<input.length()){
                        int n=(int)Math.min(input.length()-input.getFilePointer(),block.length);
                        input.readFully(block,0,n);
                        if(update(input,handle,block,n)) break;
                    }
                    update(input,handle,block,0);
                    offset=input.getFilePointer()/32000.;
                    pause=new Pause();
                } finally { close(handle); }
            }
            JSONArray saved=new JSONArray();
            for(String line:finals.toString("UTF-8").split("\n")){
                if(!line.isEmpty()) saved.put(new JSONObject(line).getString("text"));
            }
            return new JSONObject().put("frames",frames).put("saved",saved)
                .put("live",rows(live)).put("base",rows(base)).put("duration",input.length()/32);
        }
    }

    public static void main(String[] args) throws Exception {
        JSONArray sessions=new JSONArray();
        for(int i=1;i<args.length;i++) sessions.put(new Meeting(args[0]).replay(args[i]));
        System.out.println(sessions);
    }
}

// Record UTF-16 ranges from the Android styling algorithm on the host JVM.
class Spanned { static final int SPAN_EXCLUSIVE_EXCLUSIVE=33; }
class ForegroundColorSpan { ForegroundColorSpan(int color){} }
class SpannableString {
    final String text;
    final JSONArray runs=new JSONArray();
    SpannableString(String text){this.text=text;}
    void setSpan(Object style,int from,int to,int flags){runs.put(new JSONArray().put(from).put(to));}
}
class SpannedString implements CharSequence {
    final SpannableString value;
    SpannedString(SpannableString value){this.value=value;}
    public int length(){return value.text.length();}
    public char charAt(int i){return value.text.charAt(i);}
    public String toString(){return value.text;}
    public CharSequence subSequence(int i,int j){return value.text.substring(i,j);}
}
