package jp.jimaku.mobile;

import android.content.Context;
import android.os.SystemClock;
import com.k2fsa.sherpa.onnx.*;
import java.io.*;
import java.nio.file.*;
import java.util.Arrays;
import java.util.function.BooleanSupplier;
import jimaku.cleanup.JapaneseCleanup;
import org.json.*;
import static java.nio.charset.StandardCharsets.UTF_8;

/** Own both native sessions on the recognition worker, never on the capture thread. */
final class Nano implements AutoCloseable {
    private static final int RATE=16000, FRAME=512;
    private final OfflineRecognizer recognizer;
    private final Vad vad;
    private final InputLanguage mode;
    private Speakers speakers;

    private static String asset(Context ctx,String name) throws IOException {
        File dir=new File(ctx.getNoBackupFilesDir(),"nano-v24");
        Files.createDirectories(dir.toPath());
        File file=new File(dir,new File(name).getName());
        if (!file.isFile()) {
            Path tmp=new File(dir,"staging").toPath();
            try (InputStream in=ctx.getAssets().open(name)) {
                Files.copy(in,tmp,StandardCopyOption.REPLACE_EXISTING);
                Files.move(tmp,file.toPath(),StandardCopyOption.ATOMIC_MOVE);
            } finally { Files.deleteIfExists(tmp); }
        }
        return file.getAbsolutePath();
    }

    Nano(Context ctx,InputLanguage mode) throws IOException {
        this.mode=mode;
        OfflineRecognizerConfig config=new OfflineRecognizerConfig();
        OfflineModelConfig model=config.getModelConfig();
        model.setNumThreads(4);
        model.setTokens(asset(ctx,"tokens.txt"));
        OfflineCohereTranscribeModelConfig nano=model.getCohereTranscribe();
        nano.setEncoder(asset(ctx,"encoder.onnx"));
        nano.setDecoder(asset(ctx,"decoder.onnx"));
        nano.setLanguage(mode==InputLanguage.AUTO?"":mode.code);
        VadModelConfig detector=new VadModelConfig();
        detector.getSileroVadModelConfig().setModel(asset(ctx,"vad/silero_vad.onnx"));
        vad=new Vad(null,detector);
        try { recognizer=new OfflineRecognizer(null,config); }
        catch (RuntimeException | Error failure) { vad.release(); throw failure; }
        try { speakers=new Speakers(asset(ctx,"cam-v1.onnx")); }
        catch (IOException | RuntimeException | LinkageError error) {
            android.util.Log.w("Jimaku","Continuing without speakers",error);
        }
    }

    public void close() {
        if (speakers!=null) speakers.close();
        try { recognizer.release(); } finally { vad.release(); }
    }

    private String decode(float[] pcm) {
        return decode(pcm,false);
    }

    private String decode(float[] pcm,boolean retry) {
        OfflineStream stream=recognizer.createStream();
        try {
            stream.setOption("transcript_mode","verbatim");
            // The Japanese prior is calibrated for the pinned v24 Nano weights.
            if (mode==InputLanguage.AUTO) stream.setOption("languages",retry?"en":"ja:2.1,en");
            stream.acceptWaveform(pcm,RATE);
            recognizer.decode(stream);
            return recognizer.getResult(stream).getText().trim();
        } finally { stream.release(); }
    }

    private String display(JapaneseCleanup cleanup,String text) {
        return mode.detected(text).equals("ja")?cleanup.apply(text).text:text;
    }

    private int window=4;
    private Agreement agreement=new Agreement();
    private TurnLayout.Timeline timeline=new TurnLayout.Timeline();

    private void preview(float[] data,int size,long start,Transcript live,JapaneseCleanup cleanup) throws Exception {
        int from=Math.max(0,size-window*RATE);
        long before=SystemClock.elapsedRealtime();
        String raw=decode(Arrays.copyOfRange(data,from,size));
        long elapsed=SystemClock.elapsedRealtime()-before;
        if (elapsed>850) window=Math.max(3,window-1);
        else if (elapsed<500 && from>0) window=Math.min(6,window+1);
        String text=agreement.update(raw,from>0);
        if (text==null && from>0 && size<=8*RATE)
            text=agreement.update(decode(Arrays.copyOf(data,size)),false);
        if (text==null) return;
        timeline.add((start+size)/(double)RATE,display(cleanup,agreement.hypothesis()));
        // Render from raw text on every pass so a filler at the start
        // does not shift the entire row when this view becomes final.
        String body=display(cleanup,text);
        String prefix=display(cleanup,agreement.fixed);
        TurnLayout layout=speakers==null?TurnLayout.EMPTY:speakers.preview(start,size,data,body,timeline);
        synchronized(live) {
            live.draftTime=Transcript.time(start/RATE);
            live.draftLayout=layout;
            live.draft=Preview.nano(body,body.startsWith(prefix) ? prefix.length() : 0);
        }
    }

    private void commit(float[] data,int size,int speechEnd,long start,Transcript live,
                        JapaneseCleanup cleanup,OutputStream out) throws Exception {
        if (speakers!=null) speakers.flush(data,size);
        JSONArray turns=speakers==null?new JSONArray():speakers.finish(start,size,data,timeline);
        if (!splitTurns(data,size,start,turns,live,cleanup,out)) {
            String raw=decode(Arrays.copyOf(data,size));
            String source=agreement.finish(raw);
            if (speakers!=null && speechEnd>0 && turns.length()==1 && TurnLayout.replyStart(source)>0)
                speakers.checkReply(data,speechEnd,start,turns);
            publish(start,start+size,turns,raw,source,data,0,live,cleanup,out);
        }
        agreement=new Agreement();
        timeline=new TurnLayout.Timeline();
    }

    // A single decoder prompt can drop a whole language at a speaker change.
    // Keep the normal full decode for uncertain or same-language turns.
    private boolean splitTurns(float[] data,int size,long start,JSONArray turns,Transcript live,
                               JapaneseCleanup cleanup,OutputStream out) throws Exception {
        if (mode!=InputLanguage.AUTO || turns.length()<2) return false;
        int count=turns.length();
        int[] cuts=new int[count+1];
        cuts[count]=size;
        for (int i=1;i<=count;i++) {
            if(i<count) {
                int at=(int)(Math.round(turns.getJSONObject(i).getDouble("start")*RATE)-start);
                cuts[i]=InputLanguage.boundary(data,size,at);
            }
            if(cuts[i]-cuts[i-1]<RATE) return false;
        }
        String[] parts=new String[count];
        boolean changed=false;
        for(int i=0;i<count;i++) {
            parts[i]=decode(Arrays.copyOfRange(data,cuts[i],cuts[i+1]));
            String lang=mode.detected(parts[i]);
            if(lang.equals("auto")) return false;
            if(i>0 && !lang.equals(mode.detected(parts[i-1]))) changed=true;
        }
        if(!changed) {
            timeline.segments(parts);
            return false;
        }
        for(int i=0;i<count;i++) {
            JSONObject turn=turns.getJSONObject(i);
            turn.put("start",(start+cuts[i])/(double)RATE).put("end",(start+cuts[i+1])/(double)RATE);
            publish(start+cuts[i],start+cuts[i+1],new JSONArray().put(turns.get(i)),
                    parts[i],parts[i],data,cuts[i],live,cleanup,out);
        }
        return true;
    }

    private void publish(long start,long end,JSONArray turns,String raw,String source,
                         float[] data,int offset,Transcript live,JapaneseCleanup cleanup,OutputStream out) throws Exception {
        if (!source.isEmpty()) {
            String lang=mode.detected(source);
            String corrected=source;
            if(mode==InputLanguage.AUTO && lang.equals("ja")) {
                corrected=TermRetry.recover(source,()->{
                    try { return decode(Arrays.copyOfRange(data,offset,offset+(int)(end-start)),true); }
                    catch(RuntimeException ignored) { return ""; }
                });
            }
            JapaneseCleanup.Result result=lang.equals("ja")?cleanup.apply(corrected):null;
            JSONObject line=new JSONObject().put("start",start/(double)RATE)
                    .put("end",end/(double)RATE).put("source",source)
                    .put("inputLanguage",mode.code).put("language",lang)
                    .put("text",result==null?source:result.text)
                    .put("rules",result==null?new JSONArray():new JSONArray(result.rules))
                    .put("version",result==null?0:result.version).put("engine","cohere-2-nano-v24");
            line.put("turns",turns);
            if(!corrected.equals(source)) line.getJSONArray("rules").put("term-retry");
            TurnLayout committed=timeline.save(line);
            if (!raw.equals(source)) line.put("firstPass",raw);
            out.write((line.toString()+"\n").getBytes(UTF_8));
            synchronized(live) {
                live.append(line,committed);
                live.draft="";
            }
        }
    }

    void process(RandomAccessFile audio,OutputStream out,Transcript live,
                 JapaneseCleanup cleanup,BooleanSupplier done) throws Exception {
        byte[] bytes=new byte[FRAME*2];
        float[] frame=new float[FRAME], data=new float[12*RATE+FRAME];
        long pos=0;
        int size=0, quiet=0, next=RATE, speech=0;
        while (true) {
            boolean stopped=done.getAsBoolean();
            long remaining=audio.length()-audio.getFilePointer();
            if (!stopped && remaining<bytes.length) { Thread.sleep(16); continue; }
            if (remaining==0) break;
            int n=(int)Math.min(remaining,bytes.length);
            if ((n&1)!=0) throw new IOException("Incomplete PCM16 frame");
            audio.readFully(bytes,0,n);
            Arrays.fill(frame,0);
            for (int i=0;i<n/2;i++)
                frame[i]=((bytes[2*i]&255)|(bytes[2*i+1]<<8))/32768f;
            System.arraycopy(frame,0,data,size,n/2);
            size+=n/2;
            pos+=n/2;
            boolean talking=vad.compute(frame)>=0.4f;
            if (talking) {
                quiet=0;
                speech+=n/2;
            } else quiet+=n/2;
            if (speech==0 && size>10*FRAME) {
                // Keep consonants preceding VAD onset.
                System.arraycopy(data,size-10*FRAME,data,0,10*FRAME);
                size=10*FRAME;
            }
            if (speakers!=null && speech>=3*FRAME) speakers.feed(data,size,n/2,talking);
            boolean silence=quiet>=mode.silenceSamples(speech);
            if (speech>0 && (silence || size>=12*RATE)) {
                if (speech>=3*FRAME) commit(data,size,silence?size-quiet:0,pos-size,live,cleanup,out);
                size=quiet=speech=0;
                next=RATE;
            } else if (!stopped && speech>=3*FRAME && size>=next && quiet<4*FRAME
                    && remaining<=RATE/2) {
                // Skip obsolete previews while catching up, never skip final audio.
                preview(data,size,pos-size,live,cleanup);
                next=size+RATE*9/10;
            }
        }
        if (speech>0) commit(data,size,0,pos-size,live,cleanup,out);
    }
}
