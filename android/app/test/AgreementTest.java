package jp.jimaku.mobile;

public final class AgreementTest {
    static void eq(String want,String got) {
        if (!java.util.Objects.equals(want,got)) throw new AssertionError(want+" != "+got);
    }
    public static void main(String[] args) {
        Agreement a=new Agreement();
        eq("最初の発言で",a.update("最初の発言です",false));
        eq("最初の発言ですが次の話です",a.update("最初の発言ですが次の話です",false));
        eq("最初の発言です",a.fixed);
        eq("最初の発言ですが次の話です続き",a.update("発言ですが次の話です続き",true));
        eq(null,a.update("別の部分",true));
        eq("最初の発言ですが次の話です続き",a.finish(""));
        eq("最初の発言ですが次の話です続き",a.finish("冒頭の発言ですが次の話です続き"));
        Agreement pause=new Agreement();
        pause.update("そうです。",false);
        pause.update("そうです。",false);
        eq("そうです。はい",pause.finish("そうですはい"));
        eq("そうです。はい",pause.finish("そうです、はい"));
        Agreement b=new Agreement();
        eq("𠮷田さんに",b.update("𠮷田さんに",false));
        eq("𠮷田さんには",b.update("𠮷田さんには",false));
        eq("𠮷田さんに",b.fixed);
        eq("はいはい",new Agreement().finish("はいはい"));
    }
}
