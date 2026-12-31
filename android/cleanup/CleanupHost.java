import jimaku.cleanup.JapaneseCleanup;
import org.json.JSONArray;
import org.json.JSONObject;

import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;

/** Exercise the Android implementation on a desktop JVM without the Android SDK. */
public final class CleanupHost {
    private final JSONObject config;
    private final JapaneseCleanup defaults;

    private CleanupHost(JSONObject config) throws Exception {
        this.config = config;
        defaults = new JapaneseCleanup(config, new JSONObject());
    }

    private JSONObject run(JSONObject row) throws Exception {
        JapaneseCleanup processor = row.has("dictionary")
                ? new JapaneseCleanup(config, row.getJSONObject("dictionary")) : defaults;
        JapaneseCleanup.Result result = processor.apply(row.getString("source"));
        return new JSONObject().put("text", result.text)
                .put("rules", new JSONArray(result.rules)).put("version", result.version);
    }

    public static void main(String[] args) throws Exception {
        CleanupHost host = new CleanupHost(new JSONObject(Files.readString(Path.of(args[0]))));
        if (args.length == 2) {
            JSONArray fixtures = new JSONArray(Files.readString(Path.of(args[1])));
            for (int i = 0; i < fixtures.length(); i++) {
                JSONObject row = fixtures.getJSONObject(i);
                JSONObject output = host.run(row);
                if (!row.getString("text").equals(output.getString("text"))
                        || !row.getJSONArray("rules").toString().equals(output.getJSONArray("rules").toString())) {
                    throw new AssertionError("Fixture " + (i + 1) + " failed: " + output);
                }
            }
            System.out.println(fixtures.length() + " fixtures passed");
            return;
        }
        BufferedReader input = new BufferedReader(new InputStreamReader(System.in, StandardCharsets.UTF_8));
        String line;
        while ((line = input.readLine()) != null) {
            System.out.println(host.run(new JSONObject(line)));
        }
    }
}
