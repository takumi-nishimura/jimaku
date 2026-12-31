package jp.jimaku.mobile;

import android.text.Spanned;
import android.view.View;
import android.widget.TextView;
import android.util.Log;
import java.io.File;

/** Record geometry and lengths only, without writing meeting text to logcat. */
final class ReplayTrace {
    private File folder;
    private TextView draft;
    private String last="";
    private int top, count, baseline;

    private static String body(TextView row) {
        CharSequence value=row.getText();
        if (!(value instanceof Spanned)) return value.toString();
        Spanned s=(Spanned)value;
        StringBuilder result=new StringBuilder();
        for (int i=0;i<s.length();) {
            int end=s.nextSpanTransition(i,s.length(),TurnText.Heading.class);
            if (s.getSpans(i,end,TurnText.Heading.class).length==0) result.append(s,i,end);
            i=end;
        }
        return result.toString();
    }

    private static int baseline(TextView row) {
        int offset=0;
        if (row.getText() instanceof Spanned) {
            Spanned s=(Spanned)row.getText();
            for (TurnText.Heading h:s.getSpans(0,s.length(),TurnText.Heading.class))
                if (s.getSpanStart(h)==0) offset=s.getSpanEnd(h);
        }
        return row.getTotalPaddingTop()+row.getLayout().getLineBaseline(row.getLayout().getLineForOffset(offset));
    }

    void frame(Main main) {
        if (main.current!=folder) {
            folder=main.current;
            draft=null;
            last="";
            count=0;
        }
        if (folder==null || !main.liveVisible()) return;
        if (main.shown>count) {
            TextView row=(TextView)main.page.getChildAt(count);
            if (row.getLayout()==null) return;
            String text=body(row);
            int n=0;
            while (n<Math.min(text.length(),last.length()) && last.charAt(n)==text.charAt(n)) n++;
            int delta=row.getTop()-main.scroll.getScrollY()-top;
            Log.i("JimakuReplay","commit="+main.shown+" reused="+(row==draft)
                    +" deltaY="+delta+" replacedTail="+(last.length()-n)+" chars="+text.length()
                    +" bodyDelta="+(last.isEmpty()?"none":String.valueOf(delta+baseline(row)-baseline))
                    +" intact="+Meeting.live.displayRow(count).endsWith("\n"+text));
            count=main.shown;
        }
        draft=main.draft;
        top=draft.getTop()-main.scroll.getScrollY();
        String next=draft.getVisibility()==View.VISIBLE ? body(draft) : "";
        if (!next.isEmpty() && draft.getLayout()!=null) baseline=baseline(draft);
        if (!next.equals(last)) Log.i("JimakuReplay","draft="+next.length()+" scroll="+main.scroll.getScrollY());
        last=next;
    }
}
