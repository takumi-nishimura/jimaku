package jp.jimaku.mobile;

import com.k2fsa.sherpa.onnx.*;
import java.util.*;
import java.util.concurrent.*;
import org.json.*;

/** Only the serial worker touches the native extractor and session centroids. */
final class Speakers implements AutoCloseable {
    private final SpeakerEmbeddingExtractor extractor;
    private final SpeakerTracker tracker=new SpeakerTracker();
    private final ExecutorService worker=Executors.newSingleThreadExecutor();
    private int next=16000, last, voiced, recent;
    private static final class Change {
        final int speaker,sample;
        Change(int speaker,int sample) { this.speaker=speaker; this.sample=sample; }
    }
    // Publish a new list on each transition. Readers never observe a partial update.
    private volatile List<Change> snapshot=Collections.emptyList();
    private volatile boolean failed;

    Speakers(String path) {
        extractor=new SpeakerEmbeddingExtractor(null,new SpeakerEmbeddingExtractorConfig(path,1,false,"cpu"));
    }

    TurnLayout layout(long start,int size) {
        List<TurnLayout.Turn> turns=new ArrayList<>();
        for (Change t:snapshot) turns.add(new TurnLayout.Turn(t.speaker,(start+t.sample)/16000.0));
        return new TurnLayout(start/16000.0,(start+size)/16000.0,turns);
    }

    void feed(float[] data,int size,int n,boolean speech) {
        if (speech) { voiced+=n; recent+=n; }
        if (size>=next) {
            submit(data,size,next%16000==8000);
            next+=8000;
        }
    }

    private float[] embedding(float[] window) {
        OnlineStream stream=extractor.createStream();
        try {
            stream.acceptWaveform(window,16000);
            stream.inputFinished();
            return extractor.isReady(stream) ? extractor.compute(stream) : null;
        } finally { stream.release(); }
    }

    private void submit(float[] data,int size,boolean learn) {
        int active=voiced;
        boolean identify=recent>=4000;
        if (learn) voiced=0;
        recent=0;
        last=size;
        if (failed) return;
        float[] full=learn && active>=4000 ? Arrays.copyOfRange(data,Math.max(0,size-24000),size) : null;
        float[] shortWindow=identify ? Arrays.copyOfRange(data,Math.max(0,size-16000),size) : null;
        if (full==null && shortWindow==null) return;
        worker.execute(()->{
            if (failed) return;
            try {
                if (full!=null) {
                    float[] voice=embedding(full);
                    if (voice!=null) tracker.learn(voice,active>=6400 && full.length==24000);
                }
                if (shortWindow!=null && tracker.hasAlternatives()) {
                    float[] voice=embedding(shortWindow);
                    if (voice!=null) tracker.identify(voice);
                }
                int id=tracker.speaker();
                if (id==0 || (!snapshot.isEmpty() && snapshot.get(snapshot.size()-1).speaker==id)) return;
                List<Change> updated=new ArrayList<>(snapshot);
                int at=size-tracker.lookbackSamples();
                // A delayed decision can supersede a more recent tentative change.
                while (!updated.isEmpty() && updated.get(updated.size()-1).sample>=at)
                    updated.remove(updated.size()-1);
                if (updated.isEmpty() || updated.get(updated.size()-1).speaker!=id)
                    updated.add(new Change(id,updated.isEmpty()?0:at));
                snapshot=updated;
            } catch (RuntimeException | LinkageError error) {
                failed=true;
                android.util.Log.w("Jimaku","Speaker analysis unavailable",error);
            }
        });
    }

    void flush(float[] data,int size) {
        if (size>=8000 && (size>last || voiced>0)) submit(data,size,true);
    }

    JSONArray finish(long start,int size) throws Exception {
        worker.submit(tracker::boundary).get();
        JSONArray turns=new JSONArray();
        for (int i=0;i<snapshot.size();i++) {
            Change t=snapshot.get(i);
            int end=i+1<snapshot.size()?snapshot.get(i+1).sample:size;
            turns.put(new JSONObject().put("speaker",t.speaker)
                    .put("start",(start+t.sample)/16000.0).put("end",(start+end)/16000.0));
        }
        next=16000;
        last=voiced=recent=0;
        snapshot=Collections.emptyList();
        return turns;
    }

    public void close() {
        worker.execute(extractor::release);
        worker.shutdown();
    }
}
