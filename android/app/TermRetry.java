package jp.jimaku.mobile;

import java.util.regex.*;
import java.util.function.Supplier;

/** Keep the original sentence. Only an anchored term may come from the second pass. */
final class TermRetry {
    private static final Pattern suspect=Pattern.compile(
        "(?<![A-Za-z])(?:LL|LM|DBT|DTP)(?![A-Za-z])|システムア(?![ァ-ヶー])|(?:レイレイム|エレーム|エルエム)(?=[がはをに])");
    private static final Pattern quoted=Pattern.compile("[「『“\"][^」』”\"]*(?:[」』”\"]|$)");

    static String recover(String text,Supplier<String> english) {
        Matcher match=suspect.matcher(text);
        if(!match.find())return text;
        int start=match.start(),end=match.end();
        String token=match.group();
        if(match.find())return text;
        Matcher quote=quoted.matcher(text);
        while(quote.find())if(quote.start()<=start && start<quote.end())return text;
        String after=text.substring(end).replaceFirst("^[ 　]+","");
        if(after.length()<3)return text;
        String anchor=after.substring(0,after.offsetByCodePoints(0,Math.min(6,after.codePointCount(0,after.length()))));
        anchor=anchor.replaceFirst("[^ぁ-んァ-ヶ一-鿿A-Za-z0-9].*$","");
        if(anchor.length()<3 || text.indexOf(anchor)!=text.lastIndexOf(anchor))return text;
        String target=token.startsWith("システム")?"System ?[12]":token.startsWith("D")?"DPT":"LLM";
        Matcher evidence=Pattern.compile("(?<![A-Za-z])("+target+")[ 　]*"+Pattern.quote(anchor)).matcher(english.get());
        if(!evidence.find())return text;
        String term=evidence.group(1).replaceFirst("System([12])","System $1");
        if(evidence.find())return text;
        return text.substring(0,start)+term+text.substring(end);
    }
}
