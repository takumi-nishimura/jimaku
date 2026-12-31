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
        private final Map<Double,Integer> beforeChange=new HashMap<>();
        private String[] segments;

        void add(double time,String text) { samples.put(time,text); }

        // Recognition can include the answer just before a delayed switch.
        // Check that piece of audio once, even when its voice is inconclusive.
        boolean needsCheck(double at) {
            if (beforeChange.containsKey(at)) return false;
            Map.Entry<Double,String> prior=samples.floorEntry(at);
            return prior!=null && at-prior.getKey()<.5 && replyStart(prior.getValue())>0;
        }

        void checked(double at,int speaker) { beforeChange.put(at,speaker); }

        private int replyCut(Turn change,String body) {
            if (change.speaker<=0 || beforeChange.getOrDefault(change.start,0)!=change.speaker) return -1;
            String prior=samples.floorEntry(change.start).getValue();
            return body.regionMatches(0,prior,0,contentEnd(prior)) ? replyStart(prior) : -1;
        }

        // The acoustic window is at the audio tail. Skip stale visible text,
        // or a reply that already has a turn of its own.
        int pendingReply(TurnLayout draft,String body) {
            if (draft.turns.isEmpty()) return -1;
            Turn last=draft.turns.get(draft.turns.size()-1);
            if (draft.end-last.start<1 || (last.cut>0 && !sentenceStart(body,last.cut))) return -1;
            String full=samples.get(draft.end);
            if (full==null || !full.startsWith(body) || contentEnd(full)-body.length()>6) return -1;
            int cut=replyStart(body);
            return cut>last.cut?cut:-1;
        }

        // Reuse the language check. Never splice these decodes into the text.
        void segments(String[] parts) { segments=parts; }

        private boolean supported(String body,int at,int turn) {
            if (sentenceStart(body,at)) return true;
            // A full decode can drop punctuation between turns. Require both
            // independent decodes to match directly across the proposed cut.
            if (segments==null || turn>=segments.length) return false;
            String left=segments[turn-1],right=segments[turn];
            int end=contentEnd(left);
            // Without a sentence mark, require longer matches on both sides.
            int count=end==left.length()?8:5;
            return end>=count && (end==left.length() || "。．！？!?.".indexOf(left.charAt(end))>=0)
                    && body.regionMatches(at-count,left,end-count,count) && body.regionMatches(at,right,0,count);
        }

        private int anchor(double at,String body) {
            double distance=1.1;
            int best=-1;
            for (Map.Entry<Double,String> e:samples.entrySet()) {
                double d=Math.abs(at-e.getKey());
                if (d>=distance) continue;
                String text=e.getValue();
                int n=contentEnd(text);
                if (n<2) continue;
                if (!body.regionMatches(0,text,0,Math.min(n,body.length()))) {
                    // A final particle can disappear on revision. Preserve the
                    // shared prefix instead of putting its last word on the reply.
                    if (n<9 || !sentenceStart(text,text.length()) || !body.regionMatches(0,text,0,n-1)) continue;
                    n--;
                }
                best=n;
                distance=d;
            }
            return best;
        }

        TurnLayout resolve(TurnLayout layout,String body,boolean draft) {
            if (layout.turns.size()<2) return layout;
            // The preview may be capped in the middle of a word. Locate sentence
            // breaks on the whole hypothesis, but never display its hidden tail.
            String full=samples.get(layout.end);
            if (full==null || !full.startsWith(body)) full=body;
            int[] aligned=draft?align(layout,full):null;
            List<Turn> result=new ArrayList<>();
            result.add(layout.turns.get(0));
            int from=0;
            for (int i=1;i<layout.turns.size();i++) {
                Turn t=layout.turns.get(i);
                String prefix=pinned.get(t.start);
                boolean keep=prefix!=null && body.startsWith(prefix);
                int hint=keep?prefix.length():anchor(t.start,body);
                int sentence=aligned==null?-1:aligned[i-1];
                int cut;
                if (sentence>from && sentenceStart(full,sentence) && !(keep && sentenceStart(body,hint))) {
                    cut=sentence;
                } else {
                    if (draft && hint>=contentEnd(body)) break;
                    cut=keep?hint:layout.boundary(body,from,t.start,hint);
                }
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
                int reply=last?-1:replyCut(layout.turns.get(k+1),body);
                double target=last?n:reply>0?reply:estimate(marks,end,(end-layout.start)*rate);
                Map.Entry<Double,Integer> prior=marks.floorEntry(end);
                double minimum=Math.min(3,(end-start)*rate*.45);
                double[] next=new double[n+1];
                Arrays.fill(next,Double.POSITIVE_INFINITY);
                for (int j:positions) {
                    if (j==0 || last!=(j==n)) continue;
                    char c=body.charAt(j-1);
                    double score=Math.abs(j-target);
                    // The next preview can already contain a short response.
                    // A nearby sentence end outweighs a comma inside that response.
                    if (!last && supported(body,j,k+1)) {
                        score-=Math.min(9,Math.max(3,1.2*rate));
                        int gap=j-prior.getValue();
                        // Keep a short lead-in and its comma with the answer
                        // unless the preceding speaker already said it.
                        if (gap>0 && j<target && target-j<=8 && leadIn(body,j)) score-=Math.min(2.5,.3*rate);
                        // A pre-change preview ending here corroborates this
                        // break even if a final particle appeared later.
                        if (reply<0 && prior.getValue()>0 && end-prior.getKey()<.8 && gap>=1 && gap<=2
                                && Math.abs(j-target)<=8) score-=Math.min(6,.6*rate);
                    } else if ("，、,".indexOf(c)>=0) score-=Math.min(2,.3*rate);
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
                if (prefix!=null && body.startsWith(prefix) && !supported(body,best[i],i+1)
                        && Math.abs(prefix.length()-best[i])>4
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

    private static int contentEnd(String body) {
        int i=body.length();
        while (i>0 && (punctuation(body.charAt(i-1)) || body.charAt(i-1)=='.')) i--;
        return i;
    }

    static int replyStart(String body) {
        int end=contentEnd(body);
        for (int i=end-1;i>0 && end-i<=6;i--)
            if (canStart(body.charAt(i)) && sentenceStart(body,i)) return i;
        return -1;
    }

    private static boolean leadIn(String body,int at) {
        for (int i=at+1;i<body.length() && i<=at+4;i++)
            if (punctuation(body.charAt(i))) return "，、,".indexOf(body.charAt(i))>=0;
        return false;
    }

    private static boolean sentenceStart(String body,int at) {
        int i=at;
        while (i>0 && Character.isWhitespace(body.charAt(i-1))) i--;
        if (i==0) return false;
        char c=body.charAt(i-1);
        return "。．！？!?".indexOf(c)>=0 || (c=='.' && i<at);
    }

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
