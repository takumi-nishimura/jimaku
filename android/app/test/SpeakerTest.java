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

        SpeakerTracker live=new SpeakerTracker();
        live.learn(a,true);
        live.learn(a,true);
        live.identify(b);
        live.identify(b);
        check(1,live.speaker());
        live.learn(b,true);
        live.learn(b,true);
        check(2,live.speaker());
        check(28000,live.lookbackSamples());
        live.identify(a);
        check(1,live.speaker());
        check(8000,live.lookbackSamples());

        // An isolated reply needs a clear match to an existing alternative.
        check(2,live.reply(b,1));
        check(0,live.reply(a,1));
        check(0,live.reply(c,1));
        check(0,live.reply(new float[]{.67f,.74f,0},1));
        check(0,live.reply(new float[]{0,.45f,.893f},1));
        check(1,live.speaker());
        check(8000,live.lookbackSamples());

        // A close runner-up cancels an unconfirmed switch.
        float[] weakB={0,.45f,.893f};
        live.identify(weakB);
        check(1,live.speaker());
        live.identify(new float[]{.67f,.74f,0});
        live.identify(weakB);
        check(1,live.speaker());
        live.identify(weakB);
        check(2,live.speaker());
        check(16000,live.lookbackSamples());

        // Short samples cannot create a third speaker or leak across blocks.
        live.identify(c);
        live.identify(c);
        check(2,live.speaker());
        live.boundary();
        check(0,live.speaker());
        live.identify(c);
        check(0,live.speaker());
        check(2,live.reply(b,1));
        check(0,live.speaker());
        live.identify(a);
        check(1,live.speaker());
        live.learn(c,true);
        live.learn(c,true);
        check(3,live.speaker());
        check(0,live.reply(new float[]{0,.71f,.70f},1));
        check(3,live.speaker());
    }
}
