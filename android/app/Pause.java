package jp.jimaku.mobile;

import java.util.Arrays;

/** Adaptive quiet boundaries for 16 kHz PCM16 in 80 ms blocks. */
final class Pause {
    private static final int SECOND = 32000;
    private final double[] recent = new double[50];
    private int count, elapsed, quiet;

    boolean observe(byte[] pcm, int bytes, boolean hasDraft) {
        double sum = 0;
        for (int i=0;i+1<bytes;i+=2) {
            int value = (pcm[i]&255) | (pcm[i+1]<<8);
            sum += value*value;
        }
        double rms = Math.sqrt(sum / (bytes/2));
        recent[count++ % recent.length] = rms;
        // Include up to 1.6 s of speech before the first hypothesis, not a long idle period.
        elapsed = hasDraft ? elapsed+bytes : Math.min(elapsed+bytes,20*2560);
        // The exclusive upper quartile of the last four seconds, as in the replay.
        double threshold = 12;
        if (count >= 4) {
            double[] sorted = Arrays.copyOf(recent,Math.min(count,recent.length));
            Arrays.sort(sorted);
            double index = .75*(sorted.length+1)-1;
            int lo = (int)index;
            double q = sorted[lo] + (sorted[lo+1]-sorted[lo])*(index-lo);
            threshold = Math.max(12,Math.min(90,.24*q));
        }
        quiet = hasDraft && rms < threshold ? quiet+bytes : 0;
        if (elapsed >= 25*SECOND) return true;
        if (!hasDraft || elapsed < 14*SECOND) return false;
        int blocks = elapsed >= 22*SECOND ? 1 : elapsed >= 18*SECOND ? 2 : 5;
        return quiet >= blocks*2560;
    }
}
