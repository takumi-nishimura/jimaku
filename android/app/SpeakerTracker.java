package jp.jimaku.mobile;

import java.util.ArrayList;

/** Session-local cosine clustering. A single unfamiliar voice never creates a label. */
final class SpeakerTracker {
    private final ArrayList<float[]> centers=new ArrayList<>();
    private float[] unknown;
    private int pending, current;

    // Keep display decisions independent of the slower centroid updates.
    private int displayed, candidate, lookback;

    boolean hasAlternatives() { return centers.size()>=2; }
    int speaker() { return displayed; }
    int lookbackSamples() { return lookback; }

    void learn(float[] voice,boolean sustained) {
        int count=centers.size();
        int id=observe(voice,sustained);
        if (displayed==0 || id>count) {
            displayed=id;
            candidate=0;
            lookback=28000;
        }
    }

    // Short windows can select an existing label but never modify its centroid.
    void identify(float[] voice) {
        if (!hasAlternatives()) return;
        int match=0;
        double best=.38, previous=0;
        for (int i=0;i<centers.size();i++) {
            double score=cosine(voice,centers.get(i));
            if (i+1==displayed) previous=score;
            if (score>=best) { best=score; match=i+1; }
        }
        if (match==0 || match==displayed || best-previous<.10) {
            candidate=0;
            return;
        }
        if (displayed!=0 && best<.50 && candidate!=match) {
            candidate=match;
            return;
        }
        lookback=candidate==match ? 16000 : 8000;
        displayed=match;
        candidate=0;
    }

    void boundary() {
        unknown=null;
        pending=current=0;
        displayed=candidate=lookback=0;
    }

    // A short reply may have only one usable sample. Require a clear winner
    // over every other voice, without training on it or changing tracker state.
    int reply(float[] voice,int previous) {
        int match=0;
        double best=0,runnerUp=0;
        for (int i=0;i<centers.size();i++) {
            double score=cosine(voice,centers.get(i));
            if (score>best) {
                runnerUp=best;
                best=score;
                match=i+1;
            } else if (score>runnerUp) runnerUp=score;
        }
        return match!=previous && best>=.50 && best-runnerUp>=.15 ? match : 0;
    }

    private static double cosine(float[] a,float[] b) {
        double aa=0,bb=0,ab=0;
        for (int i=0;i<a.length;i++) {
            aa+=a[i]*a[i]; bb+=b[i]*b[i]; ab+=a[i]*b[i];
        }
        return ab/Math.sqrt(aa*bb);
    }

    int observe(float[] voice,boolean sustained) {
        int match=0;
        double best=.32;
        for (int i=0;i<centers.size();i++) {
            double score=cosine(voice,centers.get(i));
            if (score>=best) { best=score; match=i+1; }
        }
        // Prefer two mutually consistent samples over a weak match to
        // a broad centroid. Never train a centroid on an ambiguous match.
        if (unknown!=null && sustained && cosine(voice,unknown)>best+.12 && best<.42)
            match=0;
        if (match==0) {
            pending=0;
            if (sustained && unknown!=null && cosine(voice,unknown)>=.40 && centers.size()<26) {
                centers.add(unknown);
                best=1;
                current=centers.size();
                unknown=null;
                match=current;
            } else {
                unknown=sustained ? voice.clone() : null;
                return current;
            }
        } else {
            unknown=null;
            if (current!=0 && current!=match && pending!=match) {
                pending=match;
                return current;
            }
            pending=0;
            current=match;
        }
        if (sustained && best>=.42) {
            float[] center=centers.get(match-1);
            for (int i=0;i<center.length;i++) center[i]+=voice[i];
        }
        return current;
    }
}
