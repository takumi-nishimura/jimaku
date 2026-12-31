package jp.jimaku.mobile;

import android.graphics.Typeface;
import android.text.*;
import android.text.style.*;
import java.util.List;

final class TurnText {
    private static final int[] COLORS={0xff006f65,0xff4756a6,0xff94451a,0xff803b83};
    private static final int[] NIGHT={0xff73d7c3,0xffb0bcff,0xffffbb87,0xffebaff0};
    private static final int STYLE=Spanned.SPAN_EXCLUSIVE_EXCLUSIVE;
    static final class Heading {}
    final SpannableStringBuilder text=new SpannableStringBuilder();
    final boolean continuation;
    final int last;

    TurnText(TurnLayout layout,String time,CharSequence body,int previous) {
        this(layout,time,body,previous,false);
    }

    TurnText(TurnLayout layout,String time,CharSequence body,int previous,boolean keepClock) {
        this(layout,time,body,previous,keepClock,false);
    }

    TurnText(TurnLayout layout,String time,CharSequence body,int previous,boolean keepClock,boolean dark) {
        this(layout,time,body,previous,keepClock,dark,null);
    }

    TurnText(TurnLayout layout,String time,CharSequence body,int previous,boolean keepClock,boolean dark,org.json.JSONObject names) {
        List<TurnLayout.Part> parts=layout.parts(body,time);
        continuation=!keepClock && parts.get(0).continues(previous);
        last=parts.get(parts.size()-1).speaker;
        for (int i=0;i<parts.size();i++) {
            TurnLayout.Part p=parts.get(i);
            if (i>0) text.append("\n\n");
            if (i>0 || !continuation) {
                int start=text.length();
                if (!p.name.isEmpty() && !(i==0 && p.continues(previous))) {
                    text.append(p.speaker%2==1?"●  ":"○  ").append(names==null?p.name:names.optString(String.valueOf(p.speaker),p.name));
                    int color=p.speaker==0?0xff536562:(dark?NIGHT:COLORS)[(p.speaker-1)%COLORS.length];
                    text.setSpan(new ForegroundColorSpan(color),start,text.length(),STYLE);
                    text.setSpan(new StyleSpan(Typeface.BOLD),start,text.length(),STYLE);
                    text.append("    ");
                }
                int clock=text.length();
                text.append(p.time);
                text.setSpan(new ForegroundColorSpan(dark?0xffaaaaaa:0xff686868),clock,text.length(),STYLE);
                text.setSpan(new RelativeSizeSpan(.83f),start,text.length(),STYLE);
                text.append('\n');
                text.setSpan(new Heading(),i==0?start:start-2,text.length(),STYLE);
            }
            int end=i+1<parts.size()?parts.get(i+1).from:body.length();
            int offset=text.length()-p.from;
            text.append(body.toString(),p.from,end);
            // A stable draft span can cross a newly inserted heading.
            if (body instanceof Spanned) {
                Spanned s=(Spanned)body;
                for (ForegroundColorSpan span:s.getSpans(p.from,end,ForegroundColorSpan.class)) {
                    int a=Math.max(p.from,s.getSpanStart(span)),b=Math.min(end,s.getSpanEnd(span));
                    if (a<b) text.setSpan(new ForegroundColorSpan(dark?0xffeeeeee:span.getForegroundColor()),offset+a,offset+b,STYLE);
                }
            }
        }
    }
}
