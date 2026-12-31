package jp.jimaku.mobile;

enum InputLanguage {
    AUTO("auto","日英自動"), JA("ja","日本語"), EN("en","English");

    final String code,label;
    InputLanguage(String code,String label) {this.code=code;this.label=label;}

    static InputLanguage read(String code) {
        for (InputLanguage lang:values()) if(lang.code.equals(code)) return lang;
        return AUTO;
    }

    String detected(String text) {
        if (this!=AUTO) return code;
        boolean latin=false;
        for (int i=0;i<text.length();) {
            int c=text.codePointAt(i);
            i+=Character.charCount(c);
            Character.UnicodeScript script=Character.UnicodeScript.of(c);
            if (script==Character.UnicodeScript.HAN || script==Character.UnicodeScript.HIRAGANA
                    || script==Character.UnicodeScript.KATAKANA) return "ja";
            if (script==Character.UnicodeScript.LATIN) latin=true;
        }
        return latin?"en":"auto";
    }

    // Silero runs on 32 ms frames. Leave short interjections more context.
    int silenceSamples(int speech) {
        return this==AUTO && speech>=16000 ? 6*512 : 12000;
    }

    // Speaker embeddings use overlapping windows. Prefer a nearby quiet
    // 160 ms interval to cutting a word at the estimated transition.
    static int boundary(float[] data,int size,int at) {
        int half=1280;
        int left=Math.max(16000,at-14400), right=Math.min(size-16000,at+14400);
        if (left>=right) return at;
        double total=0,energy=0,best=Double.MAX_VALUE;
        int cut=at;
        for(int i=left-half;i<right+half;i++) {
            double power=data[i]*data[i];
            total+=power;
            energy+=power;
            if(i>=left+half) energy-=data[i-2*half]*data[i-2*half];
            int mid=i-half+1;
            if(mid>=left && energy<best) { best=energy; cut=mid; }
        }
        return best*(right-left+2*half)<total*2*half*0.03 ? cut : at;
    }
}
