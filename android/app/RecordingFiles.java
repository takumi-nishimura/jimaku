package jp.jimaku.mobile;

import java.io.*;
import java.nio.file.*;

final class RecordingFiles {
    static void delete(File root, File folder, File active) throws IOException {
        if (!root.equals(folder.getParentFile()) || !folder.getName().matches("meeting-[0-9]{13}")
                || folder.equals(active) || Files.isSymbolicLink(folder.toPath()))
            throw new IOException("Invalid recording");
        File[] files=folder.listFiles();
        if (files==null) throw new IOException("Cannot read recording");
        // Recordings are flat. Never descend into other directories or follow links.
        for (File file:files)
            if (!Files.isRegularFile(file.toPath(),LinkOption.NOFOLLOW_LINKS))
                throw new IOException("Unexpected recording entry");
        File audio=new File(folder,"audio.pcm");
        for (File file:files) if (!file.equals(audio)) Files.delete(file.toPath());
        Files.deleteIfExists(audio.toPath());
        Files.delete(folder.toPath());
    }
}
