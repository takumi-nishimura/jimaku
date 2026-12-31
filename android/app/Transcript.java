package jp.jimaku.mobile;

import java.io.*;
import java.util.*;
import java.util.function.BiFunction;
import org.json.*;
import jimaku.cleanup.JapaneseCleanup;
import static java.nio.charset.StandardCharsets.UTF_8;

/** Publish a whole recognizer batch before the next UI refresh. */
final class Transcript {
    final List<String> rows = new ArrayList<>();
    final List<String> candidates = new ArrayList<>();
    private final Map<Integer,SortedMap<Integer,String>> inserts = new HashMap<>();
    String pending = "";

    // Positions are in the cleaned body, excluding its timestamp.
    void insert(int row, int at, String text) {
        inserts.computeIfAbsent(row,k -> new TreeMap<>()).merge(at,"〔"+text+"〕",String::concat);
    }

    synchronized String displayRow(int index) {
        String body = rows.get(index);
        SortedMap<Integer,String> extras = inserts.get(index);
        if (extras==null) return body;
        StringBuilder result = new StringBuilder();
        int start=body.indexOf('\n')+1, cursor=0;
        for (Map.Entry<Integer,String> entry:extras.entrySet()) {
            int pos=start+entry.getKey();
            if (pos<cursor || pos>body.length()) continue;
            result.append(body,cursor,pos).append(entry.getValue());
            cursor=pos;
        }
        return result.append(body.substring(cursor)).toString();
    }
    volatile CharSequence draft = "";
    String draftTime = "";
    TurnLayout draftLayout=TurnLayout.EMPTY;
    final Map<Integer,TurnLayout> layouts=new HashMap<>();
    private JSONArray committedWords;
    private double committedOffset;
    private final BiFunction<CharSequence,String,CharSequence> style;

    Transcript(BiFunction<CharSequence,String,CharSequence> style) { this.style = style; }

    synchronized void reset() {
        committedWords = null;
        rows.clear();
        layouts.clear();
        draftLayout=TurnLayout.EMPTY;
        inserts.clear();
        candidates.clear();
        pending = "";
        draft = "";
    }

    synchronized boolean hasCandidates() { return !candidates.isEmpty() || !pending.isEmpty(); }

    synchronized String alternatives() {
        return String.join("\n\n",candidates) + pending;
    }

    synchronized void finish(Review review) throws Exception {
        review.finish();
        draft = "";
    }

    private static String words(JSONArray a) throws JSONException {
        StringBuilder text = new StringBuilder();
        if (a != null) for (int i=0;i<a.length();i++) text.append(a.getJSONObject(i).getString("text"));
        return text.toString();
    }

    // Only collapse identical words from the same audio interval.
    private static boolean same(JSONObject a, JSONObject b) {
        return a.optDouble("end")>a.optDouble("start")
                && a.optDouble("start")==b.optDouble("start") && a.optDouble("end")==b.optDouble("end")
                && a.optString("text").equals(b.optString("text"));
    }

    private static JSONArray partial(JSONObject event, JSONArray committed) throws JSONException {
        JSONArray result = new JSONArray();
        for (String field : new String[]{"open","tail"}) {
            JSONArray part = event.optJSONArray(field);
            if (part==null) continue;
            outer: for (int i=0;i<part.length();i++) {
                JSONObject word = part.getJSONObject(i);
                if (committed!=null) for (int j=0;j<committed.length();j++)
                    if (same(word,committed.getJSONObject(j))) continue outer;
                for (int j=0;j<result.length();j++)
                    if (same(word,result.getJSONObject(j))) continue outer;
                result.put(word);
            }
        }
        return result;
    }

    // Only repair an isolated final commit. Keep the last draft visible while decoding.
    boolean apply(JSONArray events, JapaneseCleanup cleanup, OutputStream out, double offset, Review review) throws Exception {
        Recovery.Result repaired=null;
        if (review.recovery!=null && events.length()>0 && "commit".equals(events.getJSONObject(0).optString("type"))) {
            JSONArray a=events.getJSONObject(0).getJSONArray("words");
            boolean isolated=a.length()>0;
            for (int j=1;j<events.length();j++) {
                JSONObject e=events.getJSONObject(j);
                if (!"partial".equals(e.optString("type")) || partial(e,a).length()>0) isolated=false;
            }
            if (isolated) {
                String raw=words(a);
                double start=offset+a.getJSONObject(0).getDouble("start");
                double end=offset+a.getJSONObject(a.length()-1).getDouble("end");
                try {
                    repaired=review.recovery.run(review.gaps(start,end,raw,raw,false),raw,start,end,offset);
                } catch (IOException | JSONException failure) {
                    // The first pass and review notes remain usable if recovery fails.
                }
            }
        }
        return publish(events,cleanup,out,offset,review,repaired);
    }

    private synchronized boolean publish(JSONArray events, JapaneseCleanup cleanup, OutputStream out, double offset, Review review, Recovery.Result repaired) throws Exception {
        boolean committed = false;
        for (int i=0;i<events.length();i++) {
            JSONObject e = events.getJSONObject(i);
            if ("partial".equals(e.getString("type"))) {
                JSONArray hypothesis=partial(e,offset==committedOffset ? committedWords : null);
                String text=words(hypothesis);
                if (draft.length()==0 && hypothesis.length()>0)
                    draftTime=time((long)(offset+hypothesis.getJSONObject(0).optDouble("start",0)));
                text=review.partial(hypothesis,text,offset);
                draft = style.apply(draft,text);
            } else if ("commit".equals(e.getString("type"))) {
                JSONArray a = e.getJSONArray("words");
                if (a.length()==0) continue;
                if (committedWords!=null && offset==committedOffset && a.length()==committedWords.length()) {
                    boolean duplicate=true;
                    for (int j=0;j<a.length();j++)
                        if (!same(a.getJSONObject(j),committedWords.getJSONObject(j))) duplicate=false;
                    if (duplicate) continue;
                }
                draft = "";
                committedWords=a;
                committedOffset=offset;
                committed = true;
                String raw = words(a);
                double start=offset+a.getJSONObject(0).getDouble("start");
                double end=offset+a.getJSONObject(a.length()-1).getDouble("end");
                String source=repaired==null ? raw : repaired.text;
                JapaneseCleanup.Result r = cleanup.apply(source);
                JSONObject line = new JSONObject().put("start",repaired==null ? start : repaired.start)
                        .put("end",repaired==null ? end : repaired.end)
                        .put("source",source).put("text",r.text).put("rules",new JSONArray(r.rules)).put("version",r.version);
                if (!source.equals(raw)) line.put("firstPass",raw);
                out.write((line.toString()+"\n").getBytes(UTF_8));
                boolean remaining=false;
                for (int j=i+1;j<events.length();j++) {
                    JSONObject next=events.getJSONObject(j);
                    if ("partial".equals(next.optString("type")))
                        remaining=!words(partial(next,a)).isEmpty();
                }
                review.commit(start,end,raw,r.text,remaining,repaired);
                append(line);
                review.afterCommit();
            }
        }
        return committed;
    }

    synchronized void append(JSONObject row) throws JSONException {
        append(row,TurnLayout.read(row));
    }

    synchronized void append(JSONObject row,TurnLayout layout) throws JSONException {
        String text = row.getString("text");
        if (text.isEmpty()) return;
        if (layout!=TurnLayout.EMPTY) layouts.put(rows.size(),layout);
        rows.add(time((long)row.getDouble("start"))+"\n"+text);
    }

    static String time(long s) { return String.format(Locale.ROOT,"%02d:%02d",s/60,s%60); }
}
