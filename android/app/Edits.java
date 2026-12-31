package jp.jimaku.mobile;

import java.io.*;
import java.nio.file.*;
import java.security.*;
import java.util.*;
import org.json.*;
import static java.nio.charset.StandardCharsets.UTF_8;

/** A snapshot of one transcript and its append-only correction journal. */
final class Edits {
    static final int LIMIT=4*1024*1024;
    final List<Entry> entries=new ArrayList<>();
    private final Deque<List<Change>> history=new ArrayDeque<>();
    private final Path transcript, journal;
    private final String source, base;
    private final byte[] before;

    static final class Entry {
        final int row,part,originalSpeaker;
        final String original;
        final double start,end;
        String text;
        int speaker;

        Entry(int row,int part,String text,int speaker,double start,double end) {
            this.row=row; this.part=part;
            this.text=this.original=text;
            this.speaker=this.originalSpeaker=speaker;
            this.start=start; this.end=end;
        }

        boolean changed() { return speaker!=originalSpeaker || !text.equals(original); }
    }

    private static final class Change {
        final Entry entry;
        final String text;
        final int speaker;

        Change(Entry e,String text,int speaker) {
            entry=e; this.text=text; this.speaker=speaker;
        }

        JSONObject json() throws JSONException {
            return new JSONObject().put("row",entry.row).put("part",entry.part)
                    .put("start",entry.start).put("end",entry.end)
                    .put("original",entry.original).put("originalSpeaker",entry.originalSpeaker)
                    .put("text",text).put("speaker",speaker);
        }
    }

    private static MessageDigest digest() {
        try { return MessageDigest.getInstance("SHA-256"); }
        catch (NoSuchAlgorithmException impossible) { throw new AssertionError(impossible); }
    }

    private static String hex(MessageDigest hash) {
        StringBuilder s=new StringBuilder();
        for (byte b:hash.digest()) s.append(String.format(Locale.ROOT,"%02x",b&255));
        return s.toString();
    }

    private static byte[] read(Path file) throws IOException {
        if (Files.notExists(file,LinkOption.NOFOLLOW_LINKS)) return null;
        if (!Files.isRegularFile(file,LinkOption.NOFOLLOW_LINKS) || Files.size(file)>LIMIT)
            throw new IOException("Invalid edit journal");
        return Files.readAllBytes(file);
    }

    Edits(File folder,boolean mac) throws IOException,JSONException {
        source=mac?"mac":"live";
        journal=folder.toPath().resolve("edits.json");
        transcript=folder.toPath().resolve(mac?"mac.jsonl":"transcript.jsonl");
        MessageDigest hash=digest();
        try (BufferedReader in=new BufferedReader(new InputStreamReader(
                new DigestInputStream(Files.newInputStream(transcript),hash),UTF_8))) {
            int row=0;
            for (String s;(s=in.readLine())!=null;row++) split(row,new JSONObject(s));
        }
        base=hex(hash);
        before=read(journal);
        if (before!=null) replay(new JSONObject(new String(before,UTF_8)));
    }

    // Split the original text once. A correction must not move another turn's boundary.
    private void split(int row,JSONObject line) throws JSONException {
        String text=line.getString("text");
        if (text.isEmpty()) return;
        double start=line.getDouble("start"),end=line.optDouble("end",start);
        TurnLayout layout=TurnLayout.read(line);
        if ("mac".equals(source) && layout.turns.size()>1)
            throw new JSONException("Expected one Mac utterance per line");
        List<TurnLayout.Part> parts=layout.parts(text,"");
        for (int i=0;i<parts.size();i++) {
            TurnLayout.Part part=parts.get(i);
            boolean last=i+1==parts.size();
            int to=last?text.length():parts.get(i+1).from;
            double a=i==0?start:layout.turns.get(i).start,b=last?end:layout.turns.get(i+1).start;
            if (!(0<=a && a<=b && Double.isFinite(b)) || part.speaker<0 || part.speaker>26)
                throw new JSONException("Invalid turn");
            entries.add(new Entry(row,i,text.substring(part.from,to),part.speaker,a,b));
        }
    }

    private void replay(JSONObject document) throws JSONException,IOException {
        if (document.getInt("version")!=1) throw new IOException("Unknown edit version");
        Map<String,Entry> index=new HashMap<>();
        for (Entry e:entries) index.put(e.row+":"+e.part,e);
        JSONArray events=document.getJSONArray("events");
        for (int i=0;i<events.length();i++) {
            JSONObject event=events.getJSONObject(i);
            if (!source.equals(event.getString("source")) || !base.equals(event.getString("base"))) continue;
            List<Change> inverse=new ArrayList<>();
            JSONArray changes=event.getJSONArray("changes");
            for (int j=0;j<changes.length();j++) {
                JSONObject c=changes.getJSONObject(j);
                Entry e=index.get(c.getInt("row")+":"+c.getInt("part"));
                if (e==null || !e.original.equals(c.getString("original")) ||
                        e.originalSpeaker!=c.getInt("originalSpeaker"))
                    throw new IOException("Original turn mismatch");
                inverse.add(new Change(e,e.text,e.speaker));
                e.text=c.getString("text");
                e.speaker=c.getInt("speaker");
                if (e.speaker<0 || e.speaker>26 || e.text.isEmpty()) throw new IOException("Invalid correction");
            }
            if (event.optBoolean("undo")) {
                if (history.isEmpty()) throw new IOException("Missing edit to undo");
                history.pop();
            } else history.push(inverse);
        }
    }

    static boolean hasActiveMac(File folder) throws IOException,JSONException {
        if (Files.notExists(folder.toPath().resolve("edits.json"),LinkOption.NOFOLLOW_LINKS)
                || Files.notExists(folder.toPath().resolve("mac.jsonl"))) return false;
        return new Edits(folder,true).count()>0;
    }

    // Mac speaker IDs belong only to the exact returned transcript.
    JSONObject names(String data) throws JSONException {
        return "live".equals(source)?new JSONObject(data):macNames(data,base);
    }

    static JSONObject macNames(String data,String hash) throws JSONException {
        JSONObject value=new JSONObject(data);
        return !hash.isEmpty() && hash.equals(value.optString("base"))?value.getJSONObject("names"):new JSONObject();
    }

    String packNames(JSONObject names) throws JSONException {
        return "live".equals(source)?names.toString():
                new JSONObject().put("base",base).put("names",names).toString();
    }

    static boolean isDismissed(JSONObject dismissed,String id,String name) throws JSONException {
        Object old=dismissed.opt(id);
        if (!(old instanceof JSONArray)) return name.equals(old);
        JSONArray list=(JSONArray)old;
        for (int i=0;i<list.length();i++) if (name.equals(list.getString(i))) return true;
        return false;
    }

    private static void dismiss(JSONObject dismissed,String id,String name) throws JSONException {
        if (name.isEmpty() || isDismissed(dismissed,id,name)) return;
        JSONArray list=dismissed.optJSONArray(id);
        if (list==null) {
            // Existing phones kept just one declined name per speaker.
            list=new JSONArray();
            if (dismissed.has(id)) list.put(dismissed.getString(id));
            dismissed.put(id,list);
        }
        list.put(name);
    }

    static void decideName(JSONObject confirmed,JSONObject pending,JSONObject dismissed,
                           String id,String name,boolean reject) throws JSONException {
        if (reject) dismiss(dismissed,id,name);
        else {
            String old=confirmed.optString(id),suggestion=pending.optString(id);
            if (!name.equals(old)) dismiss(dismissed,id,old);
            if (!name.equals(suggestion)) dismiss(dismissed,id,suggestion);
            if (name.isEmpty()) confirmed.remove(id); else confirmed.put(id,name);
        }
        pending.remove(id);
    }

    Map<Integer,String> candidates(JSONObject names,String suggested,String dismissed) throws JSONException {
        Map<Integer,String> choices=new TreeMap<>();
        if (!"mac".equals(source)) return choices;
        JSONObject proposals=names(suggested),ignored=names(dismissed);
        for (Entry e:entries) {
            String k=String.valueOf(e.speaker),name=proposals.optString(k);
            if (e.speaker>0 && !names.has(k) && !name.isBlank() && !isDismissed(ignored,k,name))
                choices.put(e.speaker,name);
        }
        return choices;
    }

    List<Integer> speakers(JSONObject names) {
        SortedSet<Integer> ids=new TreeSet<>();
        for (Entry e:entries) {
            if (e.speaker>0) ids.add(e.speaker);
            if (e.originalSpeaker>0) ids.add(e.originalSpeaker);
        }
        for (int id=1;id<=26;id++) if (names.has(String.valueOf(id))) ids.add(id);
        return new ArrayList<>(ids);
    }

    static int nextSpeaker(List<Integer> used) {
        for (int id=1;id<=26;id++) if (!used.contains(id)) return id;
        return 0;
    }

    String plainText() {
        StringJoiner lines=new StringJoiner("\n");
        for (Entry entry:entries) lines.add(entry.text);
        return lines.toString();
    }

    boolean sameAssignments(Edits other) {
        if (!base.equals(other.base) || entries.size()!=other.entries.size()) return false;
        for (int i=0;i<entries.size();i++) if (entries.get(i).speaker!=other.entries.get(i).speaker) return false;
        return true;
    }

    int count() {
        int n=0;
        for (Entry e:entries) if (e.changed()) n++;
        return n;
    }

    boolean canUndo() { return !history.isEmpty(); }

    void undo() throws IOException,JSONException {
        if (canUndo()) save(history.element(),true);
    }

    void reset() throws IOException,JSONException {
        List<Change> changes=new ArrayList<>();
        for (Entry e:entries) if (e.changed()) changes.add(new Change(e,e.original,e.originalSpeaker));
        save(changes,false);
    }

    void edit(Entry selected,String text,int speaker,boolean merge) throws IOException,JSONException {
        text=text.replace("\r\n","\n").replace('\r','\n');
        if (text.isBlank() || text.codePoints().anyMatch(c->(Character.isISOControl(c) && c!='\t' && c!='\n')
                || Character.getType(c)==Character.SURROGATE)
                || speaker<0 || speaker>26 || !entries.contains(selected)
                || (merge && (speaker==0 || selected.speaker==0 || speaker==selected.speaker)))
            throw new IllegalArgumentException("Invalid correction");
        List<Change> changes=new ArrayList<>();
        if (speaker!=selected.speaker || !text.equals(selected.text)) changes.add(new Change(selected,text,speaker));
        if (merge) for (Entry e:entries)
            if (e!=selected && e.speaker==selected.speaker) changes.add(new Change(e,e.text,speaker));
        save(changes,false);
    }

    private static String fileHash(Path file) throws IOException {
        if (!Files.isRegularFile(file,LinkOption.NOFOLLOW_LINKS)) throw new IOException("Invalid transcript");
        MessageDigest hash=digest();
        try (InputStream input=new DigestInputStream(Files.newInputStream(file),hash)) {
            byte[] buffer=new byte[65536];
            while (input.read(buffer)!=-1) {}
        }
        return hex(hash);
    }

    static String macHash(File folder) throws IOException {
        Path file=folder.toPath().resolve("mac.jsonl");
        return Files.notExists(file,LinkOption.NOFOLLOW_LINKS)?"":fileHash(file);
    }

    void checkCurrent() throws IOException {
        if (!base.equals(fileHash(transcript)) || !Arrays.equals(before,read(journal)))
            throw new IOException("Recording changed");
    }

    static final class Full extends IOException {}

    // A full journal must never trap an edited transcript that blocks a newer Mac result.
    // Calculate the bytes needed for one reset per version, including the other transcript.
    private static int resetBytes(JSONArray events) throws JSONException {
        Map<String,Map<String,JSONObject>> pending=new HashMap<>();
        for (int i=0;i<events.length();i++) {
            JSONObject event=events.getJSONObject(i);
            String version=event.getString("base")+event.getString("source");
            Map<String,JSONObject> turns=pending.computeIfAbsent(version,k->new HashMap<>());
            JSONArray changes=event.getJSONArray("changes");
            for (int j=0;j<changes.length();j++) {
                JSONObject c=changes.getJSONObject(j);
                String id=c.getInt("row")+":"+c.getInt("part");
                if (c.getString("original").equals(c.getString("text"))
                        && c.getInt("originalSpeaker")==c.getInt("speaker")) turns.remove(id);
                else turns.put(id,c);
            }
        }
        int reserve=0;
        for (Map<String,JSONObject> turns:pending.values()) {
            if (turns.isEmpty()) continue;
            reserve+=192; // Event wrapper, digest, timestamp and separator.
            for (JSONObject c:turns.values()) {
                JSONObject reset=new JSONObject(c,new String[]{"row","part","start","end","original","originalSpeaker"});
                reset.put("text",c.getString("original")).put("speaker",c.getInt("originalSpeaker"));
                reserve+=reset.toString().getBytes(UTF_8).length+1;
            }
        }
        return reserve;
    }

    private void save(List<Change> changes,boolean undo) throws JSONException,IOException {
        if (changes.isEmpty()) return;
        JSONObject document=before==null?new JSONObject().put("version",1).put("events",new JSONArray())
                :new JSONObject(new String(before,UTF_8));
        JSONArray batch=new JSONArray();
        for (Change change:changes) batch.put(change.json());
        JSONObject event=new JSONObject().put("source",source).put("base",base)
                .put("at",System.currentTimeMillis()).put("changes",batch);
        if (undo) event.put("undo",true);
        JSONArray events=document.getJSONArray("events").put(event);
        byte[] data=document.toString().getBytes(UTF_8);
        if (data.length>LIMIT || (data.length>LIMIT/3 && data.length+resetBytes(events)>LIMIT))
            throw new Full();
        synchronized (Edits.class) {
            checkCurrent();
            Path tmp=Files.createTempFile(journal.getParent(),"edits-",".tmp");
            try {
                try (FileOutputStream out=new FileOutputStream(tmp.toFile())) {
                    out.write(data);
                    out.getFD().sync();
                }
                Files.move(tmp,journal,StandardCopyOption.ATOMIC_MOVE,StandardCopyOption.REPLACE_EXISTING);
            } finally { Files.deleteIfExists(tmp); }
        }
    }
}
