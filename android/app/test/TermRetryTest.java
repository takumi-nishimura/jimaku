package jp.jimaku.mobile;

public class TermRetryTest {
    static void expect(String source,String english,String expected) {
        if (!TermRetry.recover(source,()->english).equals(expected)) throw new AssertionError(source);
    }
    public static void main(String[] args) {
        expect("LLが計画する","LLMが計画する","LLMが計画する");
        expect("レイレイムが切れてます","LLMが切れてます","LLMが切れてます");
        expect("システムアの方はもう","System 1 の方はもう","System 1の方はもう");
        expect("LLが計画する","LLMが異なる","LLが計画する");
        expect("LLが計画する","LLMが計画するLLMが計画する","LLが計画する");
        for(String s:new String[]{"「LLが計画する」","LLMで","LLが","LLが対象とLMが対象","システムツールです"}) {
            if(!s.equals(TermRetry.recover(s,()->{throw new AssertionError(s);})))throw new AssertionError();
        }
    }
}
