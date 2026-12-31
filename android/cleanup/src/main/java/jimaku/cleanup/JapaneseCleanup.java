package jimaku.cleanup;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.Iterator;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/** Instantiate once per dictionary and run only on final Japanese ASR text. */
public final class JapaneseCleanup {
    public static final class Result {
        public final String text;
        public final List<String> rules;
        public final int version;

        private Result(String text, Set<String> rules, int version) {
            this.text = text;
            this.rules = Collections.unmodifiableList(new ArrayList<>(rules));
            this.version = version;
        }
    }

    private static final Pattern TRIM = Pattern.compile("^[\\p{Zs}\\t]+|[\\p{Zs}\\t]+$");
    private static final Pattern INVALID = Pattern.compile("[\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}]");
    private final int version;
    private final Pattern quotes, filler, repeated, terms;
    private final List<Pattern> afterFiller = new ArrayList<>();
    private final List<String> delimiters = new ArrayList<>();
    private final String separator;
    private final Map<String, String> punctuation;
    private final Map<String, String> dictionary;

    public JapaneseCleanup(JSONObject config, JSONObject dictionary) throws JSONException {
        version = config.getInt("version");
        quotes = Pattern.compile(config.getString("quotes"));
        filler = Pattern.compile(config.getString("filler"));
        repeated = Pattern.compile(config.getString("repeated"));
        separator = config.getString("repeatSeparator");
        JSONArray trim = config.getJSONArray("afterFiller");
        for (int i = 0; i < trim.length(); i++) {
            afterFiller.add(Pattern.compile(trim.getString(i)));
        }
        JSONArray marks = config.getJSONArray("repeatDelimiters");
        for (int i = 0; i < marks.length(); i++) {
            delimiters.add(marks.getString(i));
        }
        punctuation = entries(config.getJSONObject("punctuation"));
        this.dictionary = entries(dictionary);
        List<String> keys = new ArrayList<>(this.dictionary.keySet());
        Collections.sort(keys, (a, b) -> b.length() - a.length());
        StringBuilder pattern = new StringBuilder();
        JSONArray groups = config.getJSONArray("termClasses");
        for (String key : keys) {
            if (pattern.length() > 0) pattern.append('|');
            String literal = Pattern.quote(key);
            for (int i=0; i<groups.length(); i++) {
                String group = "[" + groups.getString(i) + "]";
                if (key.substring(0,1).matches(group)) literal = "(?<!" + group + ")" + literal;
                if (key.substring(key.length()-1).matches(group)) literal += "(?!" + group + ")";
            }
            pattern.append(literal);
        }
        terms = keys.isEmpty() ? null : Pattern.compile(pattern.toString());
    }

    private static Map<String, String> entries(JSONObject object) throws JSONException {
        Map<String, String> entries = new HashMap<>();
        Iterator<?> keys = object.keys();
        while (keys.hasNext()) {
            String key = (String) keys.next();
            Object value = object.get(key);
            if (!(value instanceof String) || !valid(key) || !valid((String) value)) {
                throw new JSONException("Expected nonblank, single-line dictionary strings");
            }
            entries.put(key, (String) value);
        }
        return entries;
    }

    private static boolean valid(String term) {
        return !INVALID.matcher(term).find() && !TRIM.matcher(term).replaceAll("").isEmpty();
    }

    /** Match each pair against the original segment, preserving emphasis in longer runs. */
    private String collapse(String input) {
        Matcher matcher = repeated.matcher(input);
        StringBuffer output = new StringBuffer();
        while (matcher.find()) {
            String phrase = matcher.group(1);
            if (input.startsWith(phrase, matcher.end())) continue;
            boolean earlier = false;
            for (String mark : delimiters) {
                String prior = phrase + mark;
                if (input.startsWith(prior, matcher.start() - prior.length())) {
                    earlier = true;
                    break;
                }
            }
            if (!earlier) {
                matcher.appendReplacement(output, Matcher.quoteReplacement(phrase + separator));
            }
        }
        return matcher.appendTail(output).toString();
    }

    private String edit(String input, Set<String> rules) {
        String stripped = filler.matcher(input).replaceAll("");
        if (!stripped.equals(input)) rules.add("filler");
        String text = collapse(stripped);
        if (!text.equals(stripped)) rules.add("repeat");
        if (terms == null) return text;
        Matcher matches = terms.matcher(text);
        StringBuffer output = new StringBuffer();
        while (matches.find()) {
            String replacement = dictionary.get(matches.group());
            if (!matches.group().equals(replacement)) rules.add("dictionary");
            matches.appendReplacement(output, Matcher.quoteReplacement(replacement));
        }
        return matches.appendTail(output).toString();
    }

    public Result apply(String source) {
        Set<String> rules = new LinkedHashSet<>();
        Matcher protectedText = quotes.matcher(source);
        StringBuilder output = new StringBuilder();
        int start = 0;
        while (protectedText.find()) {
            output.append(edit(source.substring(start, protectedText.start()), rules));
            output.append(protectedText.group());
            start = protectedText.end();
        }
        output.append(edit(source.substring(start), rules));
        String text = output.toString();
        if (rules.contains("filler")) {
            for (Pattern pattern : afterFiller) text = pattern.matcher(text).replaceAll("");
            text = TRIM.matcher(text).replaceAll("");
        }
        String formatted = text;
        for (Map.Entry<String, String> pair : punctuation.entrySet()) {
            formatted = formatted.replace(pair.getKey(), pair.getValue());
        }
        if (!formatted.equals(text)) rules.add("punctuation");
        if (formatted.equals(source)) rules.clear();
        return new Result(formatted, rules, version);
    }
}
