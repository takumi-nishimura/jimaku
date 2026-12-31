package jp.jimaku.mobile;

import java.io.*;
import java.util.*;
import org.json.*;
import static java.nio.charset.StandardCharsets.UTF_8;

/** Keep displaced hypotheses separate from the final transcript and USB export. */
final class Review {
    static final String FILE = "review.jsonl";
    private final Transcript live;
    private final OutputStream out;
    private final List<Span> pending = new ArrayList<>();
    private Span last;
    private Span suffix;
    Recovery recovery;
    private static final int STABLE = 8;
    static final class Span {
        final double start, end;
        final String text;
        String previous="";
        JSONArray words;
        double offset;
        int row=-1, at;
        boolean stable(String part) {
            for (int i=0;i+STABLE<=part.length();i++)
                if (previous.contains(part.substring(i,i+STABLE))) return true;
            return false;
        }
        Span(double start, double end, String text) {
            this.start=start;
            this.end=end;
            this.text=text;
        }
    }

    Review(OutputStream out, Transcript live) { this.out=out; this.live=live; }

    // Estimate the lost leading edge from an unambiguous nearby matching run.
    // A small substitution near the start is common in the final pass.
    private static int lead(String old, String next) {
        if (old.startsWith(next) || next.startsWith(old)) return 0;
        int best=0, shift=0;
        for (int j=0;j<=12 && j+4<=next.length();j++) {
            String key=next.substring(j,j+4);
            int i=old.indexOf(key);
            if (i<0 || old.indexOf(key,i+1)>=0) continue;
            int n=4;
            while (i+n<old.length() && j+n<next.length() && old.charAt(i+n)==next.charAt(j+n)) n++;
            if (n>best) { best=n; shift=i-j; }
        }
        if (shift<=0 || Character.isLowSurrogate(old.charAt(shift))) return 0;
        // A spelling change (e.g. kana vs kanji) can shift the diagonal.
        // Prefer a nearby matching start immediately following punctuation.
        for (int k=Math.max(1,shift-2);k<=Math.min(old.length()-2,shift+2);k++)
            if ("、。，．？！?!".indexOf(old.charAt(k-1))>=0 && old.regionMatches(k,next,0,2)) return k;
        return shift;
    }

    String partial(JSONArray words, String text, double offset) throws JSONException {
        if (text.trim().isEmpty() || words.length()==0) return text;
        double start=offset+words.getJSONObject(0).optDouble("start");
        double end=offset+words.getJSONObject(words.length()-1).optDouble("end");
        if (!(start>=offset && end>=start)) return text;
        if (last!=null && start>=last.end && last.end-last.start>=.20) pending.add(last);
        if (last!=null && start<last.end && start>last.start+.5) {
            int cut=lead(last.text,text);
            String prefix=last.text.substring(0,cut);
            if (last.stable(prefix)) {
                text=prefix+text;
                start=last.start;
            }
        }
        Span next=new Span(start,end,text);
        next.words=words;
        next.offset=offset;
        if (last!=null && start<last.end) next.previous=last.text;
        final double from=start;
        pending.removeIf(s -> s.end>from);
        last=next;
        render();
        StringBuilder visible=new StringBuilder();
        // Keep completed utterances in the reading flow until the next commit.
        // Overlapping hypotheses have already been replaced above. Do not
        // promote these provisional spans to evidence for audio recovery.
        for (Span s:pending) {
            String part=s.text.trim();
            if (part.isEmpty()) continue;
            boolean closed="。．？！?!".indexOf(part.charAt(part.length()-1))>=0;
            if (!closed && part.codePointCount(0,part.length())<4 && !s.stable(part)) continue;
            visible.append(part);
            if (!closed && "、，".indexOf(part.charAt(part.length()-1))<0) visible.append('　');
        }
        return visible.append(text).toString();
    }

    private Span gap(Span original, double start, double end, String part, int at, String body) {
        Span result=new Span(start,end,part);
        if (at>=0 && !body.isEmpty() && original.stable(part)) {
            result.row=live.rows.size();
            result.at=at;
        }
        return result;
    }

    private static String trailingWords(Span s,double end) throws JSONException {
        StringBuilder tail=new StringBuilder();
        for (int i=s.words.length()-1;i>=0;i--) {
            JSONObject w=s.words.getJSONObject(i);
            if (!(s.offset+w.optDouble("start")>=end)) break;
            tail.insert(0,w.getString("text"));
        }
        return tail.toString();
    }

    List<Span> gaps(double start, double end, String text, String body, boolean hasRemaining) throws Exception {
        List<Span> source=new ArrayList<>(pending), missing=new ArrayList<>();
        if (last!=null) source.add(last);
        for (Span s:source) {
            if (s.end-s.start<.20) continue;
            if (s.end<=start) {
                missing.add(gap(s,s.start,s.end,s.text,0,body));
                continue;
            }
            if (text.contains(s.text)) continue;
            boolean before=s.start<start-.5, after=!hasRemaining && s.end>end+.5;
            int left=before ? lead(s.text,text) : 0;
            if (before && s.text.endsWith(text)) left=s.text.length()-text.length();
            if (left>0) missing.add(gap(s,s.start,start,s.text.substring(0,left),0,body));
            String rest=s.text.substring(left);
            String tail=after ? (rest.startsWith(text) ? rest.substring(text.length()) : trailingWords(s,end)) : "";
            if (!tail.isEmpty()) {
                missing.add(gap(s,end,s.end,tail,body.length(),body));
            } else if ((before || after) && left==0) {
                // Keep uncertain alternatives out of the reading stream.
                missing.add(s);
            }
            if (!hasRemaining && !rest.isEmpty() && (!before || left>0)) {
                if (!tail.isEmpty() && rest.endsWith(tail)) rest=rest.substring(0,rest.length()-tail.length());
                interior(s,rest,text,body,start,end,missing);
            }
        }
        return missing;
    }

    // Look for a deletion independently of a displaced prefix. Require an exact
    // left anchor and tolerate spelling changes in the closing phrase.
    private void interior(Span span,String draft,String raw,String body,double start,double end,List<Span> gaps) {
        int limit=raw.length();
        if (limit>0 && "。．".indexOf(raw.charAt(limit-1))>=0) limit--;
        if (draft.endsWith("。") || draft.endsWith("．")) draft=draft.substring(0,draft.length()-1);
        if (draft.length()-limit<STABLE || draft.length()>512) return;
        for (int i=limit-4;i>=4;i--) {
            String anchor=raw.substring(i-4,i);
            int left=draft.lastIndexOf(anchor);
            if (left<0 || draft.indexOf(anchor)!=left) continue;
            left+=4;
            String right=raw.substring(i,limit);
            int j=-1;
            for (int delta:new int[]{0,1,-1,2,-2}) {
                int k=draft.length()-right.length()+delta;
                if (k-left<STABLE || !draft.regionMatches(k,right,0,2)) continue;
                String closing=draft.substring(k);
                if (Recovery.supports(right,closing,true)
                        || (closing.length()>=4 && right.startsWith(closing))) {
                    j=k;
                    break;
                }
            }
            if (j<0) continue;
            String part=draft.substring(left,j);
            int at=body.lastIndexOf(right);
            if (at>0 && span.stable(part) && !raw.contains(part)) {
                gaps.add(gap(span,start,end,part,at,body));
                return;
            }
        }
    }

    void commit(double start, double end, String text, String body, boolean hasRemaining,
                Recovery.Result repaired) throws Exception {
        for (Span s:gaps(start,end,text,body,hasRemaining)) {
            if (repaired!=null && repaired.accepted.stream().anyMatch(x ->
                    x.start==s.start && x.end==s.end && x.text.equals(s.text))) continue;
            if (s.start>=end) suffix=s;
            else save(s);
        }
        last=null;
        pending.clear();
        render();
    }

    void afterCommit() throws Exception {
        if (suffix!=null) save(suffix);
        suffix=null;
    }

    void finish() throws Exception {
        for (Span s:pending) save(s);
        if (last!=null) save(last);
        pending.clear();
        last=null;
        render();
    }

    private void render() {
        StringBuilder buffer=new StringBuilder();
        for (Span s:pending) {
            if (!live.candidates.isEmpty() || buffer.length()>0) buffer.append("\n\n");
            buffer.append(label(s.start,s.text));
        }
        live.pending=buffer.toString();
    }

    private void save(Span s) throws Exception {
        if (s.text.trim().isEmpty()) return;
        // Keep the legacy interleaved index readable by older builds.
        JSONObject row=new JSONObject().put("index",live.rows.size()+live.candidates.size())
                .put("start",s.start).put("end",s.end).put("candidate",s.text);
        if (s.row>=0) {
            row.put("displayRow",s.row).put("at",s.at);
            live.insert(s.row,s.at,s.text);
        }
        out.write((row.toString()+"\n").getBytes(UTF_8));
        live.candidates.add(label(s.start,s.text));
    }

    static String label(double start,String text) {
        return Transcript.time((long)start)+"\n"+text;
    }

    static void restore(File folder,List<String> rows) throws IOException,JSONException {
        restore(folder,rows,null);
    }

    static void restore(File folder,List<String> rows,Transcript live) throws IOException,JSONException {
        File file=new File(folder,FILE);
        if (!file.exists()) return;
        try (BufferedReader in=new BufferedReader(new FileReader(file))) {
            String line;
            while ((line=in.readLine())!=null) {
                JSONObject r=new JSONObject(line);
                if (live!=null && r.has("displayRow"))
                    live.insert(r.getInt("displayRow"),r.getInt("at"),r.getString("candidate"));
                rows.add(label(r.getDouble("start"),r.getString("candidate")));
            }
        }
    }
}
