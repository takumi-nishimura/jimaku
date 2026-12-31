package jp.jimaku.mobile;

/** A prefix is frozen only after two consecutive independent decodes agree. */
final class Agreement {
    private String previous = "";
    String fixed = "";

    String hypothesis() { return previous; }

    // A rolling decode may start mid-word. Require a unique shared anchor near
    // the old tail. If it is ambiguous, wait for the full utterance instead.
    private String join(String next) {
        int best = 3, at = -1, cut = -1;
        boolean tie = false;
        for (int i = Math.max(0,previous.length()-56); i < previous.length(); i++) {
            for (int j = 0; j < Math.min(12,next.length()); j++) {
                int n = 0;
                while (i+n < previous.length() && j+n < next.length()
                        && previous.charAt(i+n)==next.charAt(j+n)) n++;
                if (n < best || i+n < fixed.length() || i+n < previous.length()-10) continue;
                if (n == best) {
                    if (at-cut != i-j) tie = true;
                } else {
                    best=n; at=i; cut=j; tie=false;
                }
            }
        }
        if (at<0 || tie) return null;
        return previous.substring(0,at)+next.substring(cut);
    }

    // Match the immutable prefix against the closest prefix of a full decode.
    String finish(String text) {
        if (text.isEmpty()) return previous;
        if (text.startsWith(fixed)) return text;
        // A provisional full stop may disappear before the next word. It
        // must not consume that word's first character as a substitution.
        int boundary=fixed.length();
        while (boundary>0 && "。．、，！？!?".indexOf(fixed.charAt(boundary-1))>=0) boundary--;
        int[] a=fixed.substring(0,boundary).codePoints().toArray(), b=text.codePoints().toArray();
        int[] cost=new int[b.length+1];
        for (int j=0;j<=b.length;j++) cost[j]=j;
        for (int x:a) {
            int diag=cost[0]++;
            for (int j=1;j<=b.length;j++) {
                int old=cost[j];
                cost[j]=Math.min(Math.min(old,cost[j-1])+1,diag+(x==b[j-1]?0:1));
                diag=old;
            }
        }
        int end=Math.min(a.length,b.length);
        for (int j=0;j<=b.length;j++) if (cost[j]<cost[end]) end=j;
        if (boundary<fixed.length()) {
            while (end<b.length && "。．、，！？!?".indexOf(b[end])>=0) end++;
        }
        return fixed+text.substring(text.offsetByCodePoints(0,end));
    }

    String update(String text, boolean rolling) {
        String full=rolling ? join(text) : finish(text);
        if (full==null || text.isEmpty()) return null;
        int n=fixed.length();
        while (n<previous.length() && n<full.length() && previous.charAt(n)==full.charAt(n)) n++;
        if (n>0 && Character.isHighSurrogate(full.charAt(n-1))) n--;
        fixed=full.substring(0,n);
        previous=full;
        return full.substring(0,full.offsetByCodePoints(n,Math.min(6,full.codePointCount(n,full.length()))));
    }
}
