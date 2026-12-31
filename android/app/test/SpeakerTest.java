package jp.jimaku.mobile;

public final class SpeakerTest {
    static void check(int expected,int actual) {
        if (actual!=expected) throw new AssertionError(expected+" != "+actual);
    }
    public static void main(String[] args) {
        float[] a={1,0,0},b={0,1,0},c={0,0,1};
        SpeakerTracker t=new SpeakerTracker();
        check(0,t.observe(a,true));
        check(1,t.observe(a,true));
        check(1,t.observe(c,false));
        check(1,t.observe(b,true));
        check(2,t.observe(new float[]{.35f,.94f,0},true));
        check(2,t.observe(a,true));
        check(1,t.observe(a,true));
        t.boundary();
        check(0,t.observe(c,true));
        t.boundary();
        check(0,t.observe(c,true));
        check(2,t.observe(b,false));
    }
}
