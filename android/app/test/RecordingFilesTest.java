package jp.jimaku.mobile;

import java.io.IOException;
import java.nio.file.*;

public class RecordingFilesTest {
    static void reject(Path root,Path target,Path active) throws IOException {
        try {
            RecordingFiles.delete(root.toFile(),target.toFile(),active.toFile());
            throw new AssertionError("Unsafe deletion");
        } catch (IOException expected) {}
    }

    public static void main(String[] args) throws IOException {
        Path root=Files.createDirectory(Path.of(args[0],"recordings"));
        Path a=Files.createDirectory(root.resolve("meeting-1798719605001"));
        Path b=Files.createDirectory(root.resolve("meeting-1798719605002"));
        Path other=Files.createFile(b.resolve("audio.pcm"));
        for (String file:new String[]{"audio.pcm","transcript.jsonl","review.jsonl","mac.jsonl","edits.json"})
            Files.createFile(a.resolve(file));
        reject(root,a,a);
        reject(root.getParent(),a,b);
        reject(root,Files.createSymbolicLink(root.resolve("meeting-1798719605003"),b),b);
        Path link=Files.createSymbolicLink(a.resolve("link"),other);
        reject(root,a,b);
        Files.delete(link);
        if (Files.notExists(a.resolve("audio.pcm"))) throw new AssertionError();
        RecordingFiles.delete(root.toFile(),a.toFile(),b.toFile());
        if (Files.exists(a) || !Files.exists(other)) throw new AssertionError();
    }
}
