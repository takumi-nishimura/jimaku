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
    private int next=24000, last, voiced;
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
        if (speech) voiced+=n;
        if (size>=next) { submit(data,size); next+=16000; }
    }

    private void submit(float[] data,int size) {
        int active=voiced;
        voiced=0;
        last=size;
        if (failed || active<4000) return;
        float[] window=Arrays.copyOfRange(data,Math.max(0,size-24000),size);
        worker.execute(()->{
            if (failed) return;
            try {
                OnlineStream stream=extractor.createStream();
                int id;
                try {
                    stream.acceptWaveform(window,16000);
                    stream.inputFinished();
                    if (!extractor.isReady(stream)) return;
                    id=tracker.observe(extractor.compute(stream),active>=6400 && window.length==24000);
                } finally { stream.release(); }
                if (id==0 || (!snapshot.isEmpty() && snapshot.get(snapshot.size()-1).speaker==id)) return;
                List<Change> updated=new ArrayList<>(snapshot);
                updated.add(new Change(id,snapshot.isEmpty()?0:Math.max(0,size-28000)));
                snapshot=updated;
            } catch (RuntimeException | LinkageError error) {
                failed=true;
                android.util.Log.w("Jimaku","Speaker analysis unavailable",error);
            }
        });
    }

    void flush(float[] data,int size) {
        if (size>last && size>=8000) submit(data,size);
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
        next=24000;
        last=voiced=0;
        snapshot=Collections.emptyList();
        return turns;
    }

    public void close() {
        worker.execute(extractor::release);
        worker.shutdown();
    }
}
