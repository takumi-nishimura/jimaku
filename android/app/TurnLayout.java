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

        // Match a partial to the nearest prefix, tolerating spelling revisions.
        private static int match(String sample,String body) {
            int[] a=letters(sample), b=letters(body);
            if (a.length<3 || a.length>512) return -1;
            int[] cost=new int[b.length+1];
            for (int j=0;j<=b.length;j++) cost[j]=j;
            for (int x:a) {
                int diag=cost[0]++;
                for (int j=1;j<=b.length;j++) {
                    int old=cost[j];
                    cost[j]=Math.min(Math.min(cost[j-1],old)+1,diag+(x==b[j-1]?0:1));
                    diag=old;
                }
            }
            // A substitution at the end ties with deleting the final character.
            // Prefer a prefix of the original length when both are plausible.
            int best=Math.min(a.length,b.length);
            for (int j=0;j<=b.length;j++) {
                if (cost[j]<cost[best] || (cost[j]==cost[best] && Math.abs(j-a.length)<Math.abs(best-a.length)))
                    best=j;
            }
            if (best==0 || cost[best]>.24*a.length) return -1;
            for (int i=0;i<body.length();) {
                int c=body.codePointAt(i);
                i+=Character.charCount(c);
                if (Character.isLetterOrDigit(c) && --best==0) return i;
            }
            return -1;
        }

        private static int[] letters(String s) {
            return s.codePoints().filter(Character::isLetterOrDigit).map(Character::toLowerCase).toArray();
        }

        private NavigableMap<Double,Integer> anchors(TurnLayout layout,String body) {
            NavigableMap<Double,Integer> marks=new TreeMap<>();
            marks.put(layout.start,0);
            for (Map.Entry<Double,String> sample:samples.subMap(layout.start,false,layout.end,false).entrySet()) {
                int pos=match(sample.getValue(),body);
                if (pos>marks.lastEntry().getValue() && pos<body.length()) marks.put(sample.getKey(),pos);
            }
            marks.put(layout.end,body.length());
            return marks;
        }

        private static double estimate(NavigableMap<Double,Integer> marks,double at,double linear) {
            Map.Entry<Double,Integer> lo=marks.floorEntry(at),hi=marks.ceilingEntry(at);
            if (lo.getKey().equals(hi.getKey())) return lo.getValue();
            if (at-lo.getKey()<.15 && lo.getValue()>0) return lo.getValue();
            if (hi.getKey()-at<.15 && hi.getKey()<marks.lastKey()) return hi.getValue();
            double f=(at-lo.getKey())/(hi.getKey()-lo.getKey());
            return .25*linear+.75*(lo.getValue()+f*(hi.getValue()-lo.getValue()));
        }

        // Optimize all cuts together. A short turn may legitimately be a single character.
        private int[] align(TurnLayout layout,String body) {
            int n=body.length(),count=layout.turns.size();
            if (n<count || n>512 || layout.end<=layout.start) return null;
            BreakIterator chars=BreakIterator.getCharacterInstance(Locale.JAPANESE);
            chars.setText(body);
            List<Integer> positions=new ArrayList<>();
            positions.add(0);
            for (int i=chars.next();i<n && i!=BreakIterator.DONE;i=chars.next())
                if (canStart(body.charAt(i))) positions.add(i);
            positions.add(n);
            if (positions.size()<=count) return null;
            NavigableMap<Double,Integer> marks=anchors(layout,body);
            double rate=n/(layout.end-layout.start);
            int[][] back=new int[count][n+1];
            double[] prev=new double[n+1];
            Arrays.fill(prev,Double.POSITIVE_INFINITY);
            prev[0]=0;
            double start=layout.start;
            for (int k=0;k<count;k++) {
                boolean last=k==count-1;
                double end=last?layout.end:layout.turns.get(k+1).start;
                if (!(start<end && end<=layout.end) || (!last && end==layout.end)) return null;
                double target=last?n:estimate(marks,end,(end-layout.start)*rate);
                double minimum=Math.min(3,(end-start)*rate*.45);
                double[] next=new double[n+1];
                Arrays.fill(next,Double.POSITIVE_INFINITY);
                for (int j:positions) {
                    if (j==0 || last!=(j==n)) continue;
                    char c=body.charAt(j-1);
                    double score=Math.abs(j-target);
                    if (punctuation(c)) score-="，、,".indexOf(c)>=0?Math.min(2,.3*rate):Math.min(3,.45*rate);
                    for (int i:positions) {
                        if (i>=j) break;
                        double total=prev[i]+score+4*Math.max(0,minimum-(j-i));
                        if (total<next[j]) { next[j]=total; back[k][j]=i; }
                    }
                }
                prev=next;
                start=end;
            }
            int[] cuts=new int[count-1];
            int at=n;
            for (int k=count-1;k>0;k--) {
                at=back[k][at];
                cuts[k-1]=at;
            }
            return cuts;
        }

        private static boolean fragmented(int[] cuts,int length) {
            int from=0;
            for (int cut:cuts) {
                if (cut-from<=1) return true;
                from=cut;
            }
            return length-from<=1;
        }

        // Persist the best alignment; only the in-memory live row retains draft pins.
        TurnLayout save(JSONObject row) throws JSONException {
            TurnLayout layout=read(row);
            if (layout.turns.size()<2) return layout;
            String body=row.getString("text");
            int[] best=align(layout,body);
            if (best==null) {
                TurnLayout fallback=resolve(layout,body,false);
                JSONArray cuts=new JSONArray();
                for (int i=1;i<fallback.turns.size();i++) cuts.put(fallback.turns.get(i).cut);
                row.put("displayCuts",cuts);
                return fallback;
            }
            row.put("displayCuts",new JSONArray(best));
            int[] live=best.clone();
            for (int i=0;i<live.length;i++) {
                String prefix=pinned.get(layout.turns.get(i+1).start);
                if (prefix!=null && body.startsWith(prefix) && Math.abs(prefix.length()-best[i])>4
                        && prefix.length()<body.length() && canStart(body.charAt(prefix.length())))
                    live[i]=prefix.length();
            }
            if (fragmented(live,body.length())) live=best;
            List<Turn> turns=new ArrayList<>();
            turns.add(layout.turns.get(0));
            for (int i=0;i<live.length;i++) {
                Turn t=layout.turns.get(i+1);
                turns.add(new Turn(t.speaker,t.start,live[i]));
            }
            return new TurnLayout(layout.start,layout.end,turns);
        }
    }

    private static boolean punctuation(char c) { return "，、,。．！？!?".indexOf(c)>=0; }

    private static boolean canStart(char c) { return !punctuation(c) && "」』）".indexOf(c)<0 && !Character.isWhitespace(c); }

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
            if (!canStart(next)) continue;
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
