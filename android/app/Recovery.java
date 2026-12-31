package jp.jimaku.mobile;

import java.io.*;
import java.nio.ByteBuffer;
import java.util.*;
import org.json.*;
import static java.nio.charset.StandardCharsets.UTF_8;

/** A bounded second pass on the recognition thread. Never acquire the UI monitor here. */
final class Recovery {
    interface Decoder { byte[] decode(byte[] pcm); }
    private final RandomAccessFile input;
    private final Decoder decoder;
    private int calls;
    private double budget;
    private double floor, ceiling;

    Recovery(RandomAccessFile input, Decoder decoder) {
        this.input=input;
        this.decoder=decoder;
    }

    static final class Result {
        String text;
        double start,end;
        final Set<Review.Span> accepted=new HashSet<>();
        Result(String text,double start,double end) {
            this.text=text;
            this.start=start;
            this.end=end;
        }
    }

    private static String key(String s) {
        return s.replaceAll("[\\s、。，．？！?!]","");
    }

    // Compare the full strings so a few shared words cannot admit arbitrary context.
    static boolean supports(String a,String b,boolean stable) {
        if (a.length()>b.length()) { String swap=a;a=b;b=swap; }
        if (a.length()<4 || b.length()>512 || a.length()*2<b.length()) return false;
        int[] cost=new int[b.length()+1];
        for(int j=0;j<=b.length();j++) cost[j]=j;
        for(int i=1;i<=a.length();i++) {
            int diagonal=cost[0];
            cost[0]=i;
            for(int j=1;j<=b.length();j++) {
                int old=cost[j];
                cost[j]=Math.min(Math.min(cost[j-1],old)+1,diagonal+(a.charAt(i-1)==b.charAt(j-1)?0:1));
                diagonal=old;
            }
        }
        return cost[b.length()]*(stable ? 3 : 4)<=b.length();
    }

    private static boolean overlap(String left,String right) {
        for(int n=Math.min(left.length(),right.length());n>=4;n--)
            if(left.regionMatches(left.length()-n,right,0,n)) return true;
        return false;
    }

    private String decode(double from,double to) throws IOException,JSONException {
        long begin=Math.round(Math.max(floor,from)*16000)*2;
        long end=Math.round(Math.min(ceiling,to)*16000)*2;
        double seconds=(end-begin)/32000.;
        if (seconds<.2 || seconds>9 || seconds>budget || calls>=8) return "";
        calls++;
        budget-=seconds;
        ByteBuffer buffer=ByteBuffer.allocate((int)(end-begin));
        while(buffer.hasRemaining())
            if(input.getChannel().read(buffer,begin+buffer.position())<=0) return "";
        byte[] bytes=decoder.decode(buffer.array());
        if(bytes==null) return "";
        JSONArray pieces=new JSONArray(new String(bytes,UTF_8));
        StringBuilder result=new StringBuilder();
        for(int i=0;i<pieces.length();i++) {
            JSONArray words=pieces.getJSONArray(i);
            for(int j=0;j<words.length();j++) result.append(words.getJSONObject(j).getString("text"));
        }
        return result.toString().trim();
    }

    Result run(List<Review.Span> gaps,String raw,double start,double end,double offset) throws IOException,JSONException {
        Result result=new Result(raw,start,end);
        if(gaps.isEmpty()) return result;
        floor=offset;
        ceiling=input.getFilePointer()/32000.;
        budget=14;
        calls=0;
        String original=key(raw);
        StringBuilder head=new StringBuilder(),tail=new StringBuilder();
        for(Review.Span s:gaps) {
            String expected=key(s.text);
            if(expected.length()<2 || original.contains(expected)) continue;
            if(expected.length()<4) {
                // A short suffix needs fresh audio evidence. Bound the extra
                // context and never append a repeated ending or flip negation.
                if(s.start<end || s.end-s.start>5) continue;
                String check=decode(s.start,Math.min(s.end+.48,ceiling));
                String k=key(check);
                if(!k.endsWith(expected) || k.length()>expected.length()+4
                        || k.contains("ない")!=expected.contains("ない")
                        || overlap(original,k) || key(tail.toString()).contains(k)) continue;
                tail.append(check);
                result.end=Math.max(result.end,s.end);
                result.accepted.add(s);
                continue;
            }
            boolean before=s.end<=start, after=s.start>=end;
            if(!before && !after) {
                // A sentence-sized timestamp cannot locate individual words. Check both anchors.
                if(s.row<0 || s.at<=0 || s.at>=raw.length()) continue;
                double center=start+(end-start)*(s.at+s.text.length()*.5)/(raw.length()+s.text.length());
                double left=Math.max(start,Math.min(center-4,end-8));
                String check=decode(left,Math.min(end,left+8));
                String insert=s.text;
                if (!key(check).contains(expected)) {
                    // Keep only the clause before the right anchor, never its competing ending.
                    String right=raw.substring(s.at);
                    if(right.length()<2) continue;
                    int boundary=check.lastIndexOf(right.substring(0,2));
                    if(boundary<8 || "、。，．".indexOf(check.charAt(boundary-1))<0) continue;
                    insert=check.substring(0,boundary);
                    String candidate=key(insert);
                    if(candidate.length()<expected.length()*.7 || candidate.length()>expected.length()+8
                            || !candidate.endsWith(expected.substring(Math.max(0,expected.length()-12)))
                            || original.contains(candidate.substring(0,Math.min(6,candidate.length())))
                            || overlap(key(raw.substring(0,s.at)),candidate)
                            || overlap(candidate,key(right))) continue;
                }
                result.text=raw.substring(0,s.at)+insert+raw.substring(s.at);
                result.accepted.add(s);
                continue;
            }
            StringBuilder verified=new StringBuilder();
            for(double a=s.start;a<s.end && a<s.start+10;a+=5) {
                double b=Math.min(s.end,a+5);
                String check=decode(a-.32,Math.min(before?start:ceiling,b<s.end ? b : b+.48));
                String k=key(check);
                if(k.isEmpty() || original.contains(k) || key(head.toString()+tail+verified).contains(k)) continue;
                if (before ? overlap(k,original) : overlap(original,k)) continue;
                if (overlap(key(verified.toString()),k)) continue;
                verified.append(check);
            }
            String evidence=key(verified.toString());
            if (evidence.length()<4 || expected.endsWith("ない")!=evidence.endsWith("ない")) continue;
            if (overlap(key((before?head:tail).toString()),evidence)) continue;
            if (s.row>=0 && expected.contains(evidence) && evidence.length()*5>=expected.length()*3) {
                verified=new StringBuilder(s.text);
            } else if (!supports(expected,evidence,s.row>=0)) continue;
            if(before) {
                head.append(verified);
                result.start=Math.min(result.start,s.start);
            } else {
                tail.append(verified);
                result.end=Math.max(result.end,s.end);
            }
            result.accepted.add(s);
        }
        result.text=head.toString()+result.text+tail;
        return result;
    }
}
