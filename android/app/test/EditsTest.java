package jp.jimaku.mobile;

import java.io.*;
import java.nio.file.*;
import java.util.List;
import org.json.*;

final class EditsTest {
    private static void check(boolean ok) {
        if (!ok) throw new AssertionError();
    }

    interface Attempt { void run() throws Exception; }

    private static void reject(Attempt action) throws Exception {
        try {
            action.run();
            throw new AssertionError("Invalid change accepted");
        } catch (IOException | JSONException | IllegalArgumentException expected) {}
    }

    private static void checkChoices(Edits doc) throws JSONException {
        JSONObject names=new JSONObject(), candidates=new JSONObject().put("2","候補A").put("1","別話者"),
                rejected=new JSONObject();
        Edits.decideName(names,candidates,rejected,"2","候補A",true);
        check(names.length()==0 && !candidates.has("2") && candidates.has("1"));
        candidates.put("2","候補B");
        check(doc.candidates(names,doc.packNames(candidates),doc.packNames(rejected)).get(2).equals("候補B"));
        Edits.decideName(names,candidates,rejected,"2","候補B",true);
        candidates.put("2","候補A");
        check(doc.candidates(names,doc.packNames(candidates),doc.packNames(rejected)).isEmpty());
        check(Edits.isDismissed(rejected,"2","候補A") && Edits.isDismissed(rejected,"2","候補B"));
        check(!Edits.isDismissed(rejected,"1","候補A"));
        // Migrate single-name preferences and retain both earlier and later rejections.
        JSONObject legacy=new JSONObject().put("2","旧候補");
        Edits.decideName(names,candidates,legacy,"2","候補A",true);
        Edits.decideName(names,candidates,legacy,"2","候補A",true);
        check(legacy.getJSONArray("2").length()==2 && Edits.isDismissed(legacy,"2","旧候補"));
        candidates.put("2","承認名");
        String before=doc.packNames(candidates);
        Edits.decideName(names,candidates,rejected,"2","承認名",false);
        check(names.getString("2").equals("承認名") && !candidates.has("2"));
        Edits.decideName(names,candidates,rejected,"2","",false);
        check(!names.has("2") && doc.candidates(names,before,doc.packNames(rejected)).isEmpty());
        check(doc.plainText().equals("Yes"));
    }

    private static void checkSpeakers(Edits doc) throws JSONException {
        JSONObject named=new JSONObject().put("6","登録済み");
        List<Integer> ids=doc.speakers(named);
        check(ids.equals(List.of(1,2,6)) && Edits.nextSpeaker(ids)==3);
        for (int i=1;i<=26;i++) named.put(String.valueOf(i),"name");
        check(Edits.nextSpeaker(doc.speakers(named))==0);
        check(Edits.nextSpeaker(List.of(2,3))==1);
    }

    public static void main(String[] args) throws Exception {
        Path root=Files.createDirectory(Path.of(args[0],"edit-test"));
        File folder=root.toFile();
        Path live=root.resolve("transcript.jsonl"), mac=root.resolve("mac.jsonl"), edits=root.resolve("edits.json");
        String first="{\"start\":0,\"end\":3,\"text\":\"了解．次の議題です．\",\"turns\":[{\"start\":0,\"speaker\":1},{\"start\":1,\"speaker\":2}],\"displayCuts\":[3]}\n";
        String next="{\"start\":3,\"end\":4,\"text\":\"Yes\",\"turns\":[{\"start\":3,\"speaker\":2}]}\n";
        String raw="{\"start\":0,\"end\":0,\"text\":\"\"}\n"+first+next;
        Files.writeString(live,raw);
        check(Edits.macHash(folder).isEmpty());
        Files.writeString(mac,next);
        String hash=Edits.macHash(folder);
        check(hash.matches("[0-9a-f]{64}"));
        Edits a=new Edits(folder,false);
        check(!a.canUndo() && a.count()==0 && !Edits.hasActiveMac(folder));
        check(a.entries.size()==3 && a.entries.get(1).row==1 && a.entries.get(1).part==1);
        check(a.entries.get(0).end==1 && a.entries.get(1).start==1 && a.entries.get(1).end==3);
        check(a.entries.get(1).text.equals("次の議題です．"));
        a.edit(a.entries.get(1),"次の議題です．",2,false);
        check(!Files.exists(edits));
        reject(()->a.edit(a.entries.get(0)," \n　",1,false));
        reject(()->a.edit(a.entries.get(0),"X\u0007Y",1,false));
        reject(()->a.edit(a.entries.get(0),"X",27,false));
        reject(()->a.edit(a.entries.get(0),"X",0,true));
        a.edit(a.entries.get(1),"新しい議題\r\nです．",2,false);
        String one=Files.readString(edits);
        JSONObject event=new JSONObject(one).getJSONArray("events").getJSONObject(0);
        check(event.getString("source").equals("live") && event.getString("base").matches("[0-9a-f]{64}"));
        check(event.getJSONArray("changes").getJSONObject(0).getString("text").equals("新しい議題\nです．"));
        reject(()->a.edit(a.entries.get(1),"古い画面",1,false));
        check(Files.readString(edits).equals(one) && !Edits.hasActiveMac(folder));
        Edits b=new Edits(folder,false);
        check(b.count()==1 && b.entries.get(0).text.equals("了解．"));
        check(b.plainText().equals("了解．\n新しい議題\nです．\nYes"));
        check(b.sameAssignments(a));
        check(b.names("{\"1\":\"Live\"}").getString("1").equals("Live"));
        check(b.candidates(new JSONObject(),"{}","{}").isEmpty());
        b.edit(b.entries.get(1),"分割後．",1,true);
        Edits c=new Edits(folder,false);
        check(c.count()==2 && c.entries.get(2).text.equals("Yes"));
        check(!c.sameAssignments(b));
        check(c.entries.stream().allMatch(e->e.speaker==1));
        checkSpeakers(c);
        c.undo();
        Edits d=new Edits(folder,false);
        check(d.entries.get(1).text.equals("新しい議題\nです．") && d.entries.get(2).speaker==2);
        check(d.count()==1 && d.canUndo());
        Edits m=new Edits(folder,true);
        check(m.count()==0 && !m.canUndo());
        checkChoices(m);
        String suggested=m.packNames(new JSONObject().put("2","候補").put("3","不在"));
        check(Edits.macNames(suggested,hash).getString("2").equals("候補"));
        JSONObject none=new JSONObject();
        check(!none.has("2") && m.candidates(none,suggested,"{}").size()==1);
        check(m.candidates(none,suggested,"{}").get(2).equals("候補") && !none.has("2"));
        check(m.candidates(m.names(suggested),suggested,"{}").isEmpty());
        check(m.candidates(none,suggested,suggested).isEmpty());
        String different=m.packNames(new JSONObject().put("2","別人"));
        check(m.candidates(none,suggested,different).size()==1);
        check(m.names("{\"2\":\"ライブ名\"}").length()==0);
        m.edit(m.entries.get(0),"OK",0,false);
        check(Edits.hasActiveMac(folder));
        Edits n=new Edits(folder,false);
        n.undo();
        check(new Edits(folder,false).count()==0 && !new Edits(folder,false).canUndo());
        check(Edits.hasActiveMac(folder));
        Edits p=new Edits(folder,true);
        check(p.entries.get(0).speaker==0 && p.entries.get(0).text.equals("OK"));
        check(p.plainText().equals("OK") && p.speakers(none).equals(List.of(2)));
        p.reset();
        check(!Edits.hasActiveMac(folder));
        check(Files.readString(live).equals(raw) && Files.readString(mac).equals(next));
        check(new JSONObject(Files.readString(edits)).getJSONArray("events").getJSONObject(0).toString().equals(event.toString()));
        Edits q=new Edits(folder,true);
        q.undo();
        check(Edits.hasActiveMac(folder));
        Edits stale=new Edits(folder,true);
        Files.writeString(mac,next.replace("Yes","No"));
        String changed=Edits.macHash(folder);
        check(!hash.equals(changed) && Edits.macNames(suggested,changed).length()==0);
        check(Edits.macNames(suggested,"").length()==0);
        reject(()->stale.edit(stale.entries.get(0),"stale",0,false));
        Edits replacement=new Edits(folder,true);
        check(replacement.entries.get(0).text.equals("No"));
        check(replacement.names(suggested).length()==0);
        check(replacement.candidates(none,suggested,"{}").isEmpty());
        Files.writeString(edits,"{");
        reject(()->Edits.hasActiveMac(folder));
        check(Files.readString(edits).equals("{"));
        Files.delete(edits);
        Files.writeString(mac,next.replace("Yes","x".repeat(Edits.LIMIT/2)));
        Edits large=new Edits(folder,true);
        reject(()->large.edit(large.entries.get(0),"short",1,false));
        check(!Files.exists(edits));
        Files.writeString(mac,next.replace("Yes","x".repeat(Edits.LIMIT/5)));
        Edits near=new Edits(folder,true);
        near.edit(near.entries.get(0),"y".repeat(Edits.LIMIT/5),1,false);
        check(Edits.hasActiveMac(folder));
        new Edits(folder,true).reset();
        check(!Edits.hasActiveMac(folder));
        System.out.println("EditsTest passed");
    }
}
