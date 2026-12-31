package jp.jimaku.mobile;

import java.util.*;
import java.text.BreakIterator;
import org.json.*;

/** Display-only mapping. Never split the input to the recognizer or the saved row. */
final class TurnLayout {
    static final class Turn {
        final int speaker;
        final double start;
        final int cut;
        Turn(int speaker,double start) { this(speaker,start,-1); }
        Turn(int speaker,double start,int cut) { this.speaker=speaker; this.start=start; this.cut=cut; }
    }

    static final class Part {
        final int from, speaker;
        final String time, name;
        Part(int from,int speaker,String time,String name) {
            this.from=from; this.speaker=speaker; this.time=time; this.name=name;
        }
        boolean continues(int previous) { return speaker!=0 && speaker==previous; }
    }

    static final TurnLayout EMPTY=new TurnLayout(0,0,Collections.emptyList());
    final double start,end;
    final List<Turn> turns;
    TurnLayout(double start,double end,List<Turn> turns) {
        this.start=start; this.end=end; this.turns=turns;
    }

    static TurnLayout read(JSONObject row) throws JSONException {
        JSONArray a=row.optJSONArray("turns");
        if (a==null || a.length()==0) return EMPTY;
        double start=row.getDouble("start");
        JSONArray cuts=row.optJSONArray("displayCuts");
        List<Turn> turns=new ArrayList<>();
        for (int i=0;i<a.length();i++) {
            JSONObject t=a.getJSONObject(i);
            turns.add(new Turn(t.getInt("speaker"),t.optDouble("start",start),
                    cuts==null || i==0?-1:cuts.optInt(i-1,-1)));
        }
        return new TurnLayout(start,row.optDouble("end",start),turns);
    }

    // One recognition window only. Keep uncapped hypotheses off disk.
    static final class Timeline {
        private final NavigableMap<Double,String> samples=new TreeMap<>();
        private final Map<Double,String> pinned=new HashMap<>();

        void add(double time,String text) { samples.put(time,text); }

        private int anchor(double at,String body) {
            double distance=1.1;
            int best=-1;
            for (Map.Entry<Double,String> e:samples.entrySet()) {
                double d=Math.abs(at-e.getKey());
                if (d>=distance) continue;
                String text=e.getValue();
                int n=text.length();
                while (n>0 && punctuation(text.charAt(n-1))) n--;
                if (n<2 || !body.regionMatches(0,text,0,Math.min(n,body.length()))) continue;
                best=n;
                distance=d;
            }
            return best;
        }

        TurnLayout resolve(TurnLayout layout,String body,boolean draft) {
            if (layout.turns.size()<2) return layout;
            List<Turn> result=new ArrayList<>();
            result.add(layout.turns.get(0));
            int from=0;
            for (int i=1;i<layout.turns.size();i++) {
                Turn t=layout.turns.get(i);
                String prefix=pinned.get(t.start);
                boolean keep=prefix!=null && body.startsWith(prefix);
                int hint=keep?prefix.length():anchor(t.start,body);
                if (draft && hint>=body.length()) break;
                int cut=keep?hint:layout.boundary(body,from,t.start,hint);
                if (cut<=from || cut>=body.length()) break;
                pinned.put(t.start,body.substring(0,cut));
                result.add(new Turn(t.speaker,t.start,cut));
                from=cut;
            }
            return new TurnLayout(layout.start,layout.end,result);
        }

        void save(JSONObject row) throws JSONException {
            TurnLayout layout=read(row);
            if (layout.turns.size()<2) return;
            TurnLayout resolved=resolve(layout,row.getString("text"),false);
            JSONArray cuts=new JSONArray();
            for (int i=1;i<resolved.turns.size();i++) cuts.put(resolved.turns.get(i).cut);
            row.put("displayCuts",cuts);
        }
    }

    private static boolean punctuation(char c) { return "，、,。．！？!?".indexOf(c)>=0; }

    // Prefer punctuation, then the nearest safe character boundary.
    private int boundary(String body,int from,double at,int hint) {
        if (!(start<at && at<end)) return -1;
        double target=hint>from && hint<body.length()?hint:body.length()*(at-start)/(end-start);
        double radius=hint>0?4:Math.max(2,Math.min(10,body.length()*.19));
        double best=Double.MAX_VALUE;
        int cut=-1;
        BreakIterator chars=BreakIterator.getCharacterInstance(Locale.JAPANESE);
        chars.setText(body);
        for (int i=chars.following(from);i!=BreakIterator.DONE && i<body.length();i=chars.next()) {
            char next=body.charAt(i);
            if (punctuation(next) || "」』）".indexOf(next)>=0 || Character.isWhitespace(next)) continue;
            double d=Math.abs(i-target);
            char c=body.charAt(i-1);
            double score=d;
            if (d<=radius && punctuation(c)) score-=radius+("，、,".indexOf(c)>=0?1:3);
            if (score<best) { best=score; cut=i; }
        }
        return cut;
    }

    List<Part> parts(CharSequence body,String time) {
        if (turns.isEmpty()) return Collections.singletonList(new Part(0,0,time,""));
        List<Part> parts=new ArrayList<>();
        int from=0;
        for (int i=0;i<turns.size();i++) {
            Turn t=turns.get(i);
            if (i>0) {
                int cut=t.cut>from && t.cut<body.length() && !Character.isLowSurrogate(body.charAt(t.cut))
                        ?t.cut:boundary(body.toString(),from,t.start,-1);
                if (cut<0) break;
                from=cut;
            }
            parts.add(new Part(from,t.speaker,i==0?time:Transcript.time((long)t.start),"話者 "+letter(t.speaker)));
        }
        return parts;
    }

    private static String letter(int id) { return String.valueOf((char)('A'+id-1)); }
}
