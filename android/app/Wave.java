package jp.jimaku.mobile;

import android.graphics.*;
import android.widget.SeekBar;
import java.io.*;

final class Wave extends SeekBar {
    private final Paint pen=new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Main m;
    private final boolean live;
    private float[] peaks;

    Wave(Main m,boolean live) {
        super(m);
        this.m=m;
        this.live=live;
        peaks=new float[live?18:48];
        setPadding(m.dp(10),0,m.dp(10),0);
        setBackground(null);
        setThumb(null);
        setEnabled(false);
        pen.setStrokeCap(Paint.Cap.ROUND);
        if (live) setImportantForAccessibility(IMPORTANT_FOR_ACCESSIBILITY_NO);
    }

    static float peak(byte[] block,int n) {
        int peak=0;
        for (int i=1;i<n;i+=2)
            peak=Math.max(peak,Math.abs((block[i]<<8)|(block[i-1]&255)));
        return (float)Math.sqrt(peak/32768.0);
    }

    void push(float peak) {
        System.arraycopy(peaks,1,peaks,0,peaks.length-1);
        peaks[peaks.length-1]=peak;
        invalidate();
    }

    void load(File file) {
        float[] values=new float[48];
        try (RandomAccessFile input=new RandomAccessFile(file,"r")) {
            byte[] block=new byte[4096];
            for (int i=0;i<values.length;i++) {
                input.seek((input.length()*i/values.length)&~1L);
                values[i]=peak(block,input.read(block));
            }
        } catch (IOException ignored) { return; }
        post(()->{peaks=values;invalidate();});
    }

    @Override protected synchronized void onDraw(Canvas canvas) {
        float step=(getWidth()-2f*getPaddingLeft())/peaks.length;
        if (step<=0) return;
        pen.setStrokeWidth(step*.5f);
        float y=getHeight()/2f;
        for (int i=0;i<peaks.length;i++) {
            float h=Math.max(1,y*.85f*peaks[i]);
            float x=getPaddingLeft()+step*(i+.5f);
            pen.setColor(live?m.muted:(i*1L*getMax()<getProgress()*1L*peaks.length?m.accent:m.edge));
            canvas.drawLine(x,y-h,x,y+h,pen);
        }
    }
}
