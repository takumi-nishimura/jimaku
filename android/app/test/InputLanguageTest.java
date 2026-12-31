package jp.jimaku.mobile;

import java.util.Arrays;

public final class InputLanguageTest {
    public static void main(String[] args) {
        InputLanguage auto=InputLanguage.AUTO;
        check(InputLanguage.read("auto")==auto && InputLanguage.read("en")==InputLanguage.EN);
        check(auto.detected("APIの仕様").equals("ja"));
        check(auto.detected("I'd like to ask.").equals("en"));
        check(auto.detected("123").equals("auto"));
        check(InputLanguage.JA.detected("API").equals("ja"));
        check(InputLanguage.EN.detected("日本").equals("en"));
        check(auto.silenceSamples(16000)<4000 && auto.silenceSamples(4000)==12000);
        check(InputLanguage.JA.silenceSamples(32000)==12000);
        float[] samples=new float[80000];
        Arrays.fill(samples,0.1f);
        check(InputLanguage.boundary(samples,samples.length,46000)==46000);
        Arrays.fill(samples,36000,40000,0f);
        int cut=InputLanguage.boundary(samples,samples.length,46000);
        check(cut>=36000 && cut<40000);
    }

    static void check(boolean ok) {
        if(!ok) throw new AssertionError();
    }
}
