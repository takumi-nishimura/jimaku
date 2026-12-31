package jp.jimaku.mobile;

import android.text.SpannableString;
import android.text.Spanned;
import android.text.SpannedString;
import android.text.style.ForegroundColorSpan;

/** Display only. Compare recognizer updates, never UI refresh ticks. */
final class Preview {
    static final int INK = 0xff232e30;

    static final int STABLE_INK = 0xff495654;
    static final int LIVE_INK = 0xff707b79;

    static CharSequence nano(String text,int confirmed) {
        SpannableString display = new SpannableString(text);
        if (confirmed>0) display.setSpan(new ForegroundColorSpan(INK),0,confirmed,Spanned.SPAN_EXCLUSIVE_EXCLUSIVE);
        return new SpannedString(display);
    }

    static CharSequence update(CharSequence previous, String next) {
        if (next.isEmpty() || previous.length()==0) return next;
        String old = previous.toString();
        SpannableString display = new SpannableString(next);
        int end = 0;
        while (end < Math.min(old.length(),next.length()) && old.charAt(end)==next.charAt(end)) end++;
        if (end>0 && Character.isHighSurrogate(next.charAt(end-1))) end--;
        if (end>0) mark(display,0,end);
        // Recover matching runs after an earlier correction without freezing the suffix.
        for (int i=end; i<next.length();) {
            int remaining = next.codePointCount(i,next.length());
            if (remaining<4) break;
            int stop = next.offsetByCodePoints(i,4);
            int match = old.indexOf(next.substring(i,stop),end);
            if (match<0) {
                i = next.offsetByCodePoints(i,1);
                continue;
            }
            int j = match+stop-i;
            while (stop<next.length() && j<old.length() && next.codePointAt(stop)==old.codePointAt(j)) {
                int width = Character.charCount(next.codePointAt(stop));
                j+=width;
                stop+=width;
            }
            mark(display,i,stop);
            i=stop;
            end=j;
        }
        return new SpannedString(display);
    }

    private static void mark(SpannableString text,int start,int end) {
        text.setSpan(new ForegroundColorSpan(STABLE_INK),start,end,Spanned.SPAN_EXCLUSIVE_EXCLUSIVE);
    }
}
