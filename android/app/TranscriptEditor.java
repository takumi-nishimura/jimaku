package jp.jimaku.mobile;

import android.app.AlertDialog;
import android.content.ClipData;
import android.content.ClipDescription;
import android.content.ClipboardManager;
import android.content.SharedPreferences;
import android.os.PersistableBundle;
import android.text.*;
import android.text.method.LinkMovementMethod;
import android.text.style.*;
import android.view.*;
import android.widget.*;
import java.io.*;
import java.util.*;
import org.json.*;

/** Edit a closed recording without touching playback or the recognizer files. */
final class TranscriptEditor {
    private final Library library;
    private final Main m;
    private final SharedPreferences prefs;
    private final File folder;
    private final String key;
    private final boolean mac;
    private final TextView body, hint;
    private final Button review;
    private Edits doc;
    private JSONObject names;
    private Map<Integer,String> proposals;
    private boolean busy;

    TranscriptEditor(Library library,File folder,boolean mac,LinearLayout rows) {
        this.library=library;
        m=library.m;
        prefs=library.prefs;
        this.folder=folder;
        this.mac=mac;
        key=folder.getName();
        review=m.button("",m.soft,m.accent);
        review.setVisibility(View.GONE);
        review.setOnClickListener(v->reviewNames());
        rows.addView(review,-1,-2);
        hint=m.label("",13,m.muted);
        hint.setPadding(0,m.dp(4),0,m.dp(10));
        rows.addView(hint,-1,-2);
        body=m.label("読み込み中…",17,m.ink);
        body.setMovementMethod(LinkMovementMethod.getInstance());
        rows.addView(body,-1,-2);
    }

    private String version() { return mac?"高精度版":"ライブ版"; }

    private String nameKey() { return key+(mac?".macSpeakers":".speakers"); }

    private String label(int id) {
        if (id==0) return "話者未設定";
        String name=names.optString(String.valueOf(id));
        return "話者 "+(char)('A'+id-1)+(name.isEmpty()?"":"　"+name);
    }

    private CharSequence render(Edits snapshot,JSONObject labels) {
        SpannableStringBuilder rows=new SpannableStringBuilder();
        int previous=0;
        for (Edits.Entry e:snapshot.entries) {
            TurnLayout layout=e.speaker==0?TurnLayout.EMPTY:
                    new TurnLayout(e.start,e.end,Collections.singletonList(new TurnLayout.Turn(e.speaker,e.start)));
            TurnText turn=new TurnText(layout,Transcript.time((long)e.start),e.text,previous,false,m.dark,labels);
            if (rows.length()>0) rows.append(turn.continuation?"\n":"\n\n");
            int start=rows.length();
            rows.append(turn.text);
            if (e.changed()) {
                int marker=rows.length();
                rows.append("　修正済み");
                rows.setSpan(new ForegroundColorSpan(m.muted),marker,rows.length(),Spanned.SPAN_EXCLUSIVE_EXCLUSIVE);
                rows.setSpan(new RelativeSizeSpan(.72f),marker,rows.length(),Spanned.SPAN_EXCLUSIVE_EXCLUSIVE);
            }
            rows.setSpan(new ClickableSpan() {
                public void onClick(View widget) { if (!busy && doc==snapshot) edit(e); }
                public void updateDrawState(TextPaint paint) { /* Keep the speaker and clock styles. */ }
            },start,rows.length(),Spanned.SPAN_EXCLUSIVE_EXCLUSIVE);
            previous=turn.last;
        }
        return rows.length()==0?"確定した発話はありません．":rows;
    }

    interface Operation { void run() throws IOException,JSONException; }

    private void update(Operation op) {
        if (busy || library.editor!=this) return;
        busy=true;
        new Thread(()->{
            try { op.run(); }
            catch (IOException | JSONException | IllegalArgumentException e) {
                m.runOnUiThread(()->{
                    String reason=e instanceof Edits.Full?"原文に戻すための容量を残すと，修正履歴が上限を超えます":"修正を保存できませんでした";
                    if (library.editor==this) Toast.makeText(m,reason,Toast.LENGTH_LONG).show();
                });
            }
            load();
        },"edit").start();
    }

    // Run on a worker. Keep the same TextView and player across edits.
    void load() {
        try {
            Edits next=new Edits(folder,mac);
            if (mac && doc!=null && !next.sameAssignments(doc)) prefs.edit().remove(key+".macCandidates").apply();
            JSONObject labels=next.names(prefs.getString(nameKey(),"{}"));
            Map<Integer,String> choices=next.candidates(labels,prefs.getString(key+".macCandidates","{}"),
                    prefs.getString(key+".macDismissed","{}"));
            CharSequence content=render(next,labels);
            int count=next.count();
            m.runOnUiThread(()->{
                if (library.editor!=this) return;
                doc=next;
                names=labels;
                proposals=choices;
                busy=false;
                review.setVisibility(choices.isEmpty()?View.GONE:View.VISIBLE);
                review.setText("話者名の候補を確認（"+choices.size()+"件）");
                hint.setText(next.entries.isEmpty()?"":"発話をタップして本文・話者を編集"+(count==0?"":"　修正 "+count+"件"));
                body.setText(content);
            });
        } catch (IOException | JSONException e) {
            CharSequence original=History.read(folder,m.dark,mac,null);
            m.runOnUiThread(()->{
                if (library.editor!=this) return;
                doc=null;
                busy=false;
                review.setVisibility(View.GONE);
                hint.setText("修正を読み込めないため，原文を表示しています");
                body.setText(original);
            });
        }
    }

    private void edit(Edits.Entry e) {
        library.pause();
        LinearLayout panel=m.stack(true);
        panel.setPadding(m.dp(20),0,m.dp(20),0);
        EditText field=new EditText(m);
        field.setText(e.text);
        field.setHint("発話の本文");
        field.setMinLines(2);
        field.setMaxLines(5);
        panel.addView(field,-1,-2);
        Spinner speaker=new Spinner(m,Spinner.MODE_DIALOG);
        List<Integer> ids=doc.speakers(names);
        int next=Edits.nextSpeaker(ids);
        ids.add(0,0);
        if (next>0) ids.add(next);
        String[] labels=ids.stream().map(id->id==next && id>0?"追加　"+label(id):label(id)).toArray(String[]::new);
        ArrayAdapter<String> adapter=new ArrayAdapter<>(m,android.R.layout.simple_spinner_item,labels);
        adapter.setDropDownViewResource(android.R.layout.simple_spinner_dropdown_item);
        speaker.setAdapter(adapter);
        speaker.setPrompt("話者を選択");
        speaker.setSelection(ids.indexOf(e.speaker));
        panel.addView(speaker,-1,m.dp(52));
        CheckBox merge=new CheckBox(m);
        merge.setVisibility(View.GONE);
        panel.addView(merge,-1,-2);
        int[] counts=new int[27];
        for (Edits.Entry entry:doc.entries) counts[entry.speaker]++;
        speaker.setOnItemSelectedListener(new AdapterView.OnItemSelectedListener(){
            public void onNothingSelected(AdapterView<?> view) {}
            public void onItemSelected(AdapterView<?> view,View item,int position,long row) {
                int id=ids.get(position);
                boolean canMerge=id!=e.speaker && id!=0 && e.speaker!=0 && counts[id]>0 && counts[e.speaker]>1;
                merge.setChecked(false);
                merge.setVisibility(canMerge?View.VISIBLE:View.GONE);
                if (canMerge) merge.setText(label(e.speaker)+"の全"+counts[e.speaker]+"件を"+label(id)+"に統合");
            }
        });
        AlertDialog.Builder builder=new AlertDialog.Builder(m).setTitle(Transcript.time((long)e.start)+"　発話を編集")
                .setView(panel).setPositiveButton("保存",null).setNegativeButton("キャンセル",null);
        if (e.changed()) builder.setNeutralButton("原文に戻す",(d,i)->update(()->doc.edit(e,e.original,e.originalSpeaker,false)));
        AlertDialog dialog=builder.show();
        dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(v->{
            String text=field.getText().toString();
            if (text.isBlank()) {field.setError("本文を入力してください");return;}
            int target=ids.get(speaker.getSelectedItemPosition());
            boolean all=merge.isChecked();
            dialog.dismiss();
            update(()->doc.edit(e,text,target,all));
        });
    }

    void options(Map<String,Runnable> menu) {
        if (doc==null || busy) return;
        if (!doc.entries.isEmpty()) menu.put("本文をコピー",this::copyText);
        if (!proposals.isEmpty()) menu.put("話者名の候補を確認",this::reviewNames);
        if (names.length()>0 || doc.entries.stream().anyMatch(e->e.speaker>0))
            menu.put(version()+"の話者名を変更",this::rename);
        if (doc.canUndo()) menu.put("直前の発話編集を取り消す",()->update(doc::undo));
        if (doc.count()>0) menu.put(version()+"の発話をすべて原文に戻す",()->
                new AlertDialog.Builder(m).setTitle(version()+"の修正を取り消しますか？")
                        .setMessage("この版で編集した"+doc.count()+"件の本文と話者の割り当てを元に戻します．")
                        .setPositiveButton("原文に戻す",(d,i)->update(doc::reset))
                        .setNegativeButton("キャンセル",null).show());
    }

    private void copyText() {
        if (busy || library.editor!=this || doc==null) return;
        ClipData clip=ClipData.newPlainText("jimaku",doc.plainText());
        PersistableBundle extras=new PersistableBundle();
        extras.putBoolean(ClipDescription.EXTRA_IS_SENSITIVE,true);
        clip.getDescription().setExtras(extras);
        try {
            m.getSystemService(ClipboardManager.class).setPrimaryClip(clip);
        } catch (RuntimeException e) {
            Toast.makeText(m,"本文をコピーできませんでした",Toast.LENGTH_LONG).show();
        }
    }

    private void rename() {
        List<Integer> ids=doc.speakers(names);
        new AlertDialog.Builder(m).setTitle(version()+"の話者名を変更")
                .setItems(ids.stream().map(this::label).toArray(String[]::new),(d,i)->{
                    String k=String.valueOf(ids.get(i));
                    library.input("話者名（空欄で解除）",names.optString(k),name->saveName(k,name.strip(),false));
                }).setNegativeButton("キャンセル",null).show();
    }

    private void reviewNames() {
        if (busy || proposals.isEmpty()) return;
        List<Integer> ids=new ArrayList<>(proposals.keySet());
        String[] items=ids.stream().map(id->label(id)+"　→　"+proposals.get(id)).toArray(String[]::new);
        new AlertDialog.Builder(m).setTitle("話者名の候補を確認")
                .setItems(items,(d,i)->{
                    int id=ids.get(i);
                    String name=proposals.get(id), k=String.valueOf(id);
                    Edits.Entry example=doc.entries.stream().filter(e->e.speaker==id).findFirst().get();
                    new AlertDialog.Builder(m).setTitle(label(id)+"を「"+name+"」にしますか？")
                            .setMessage("この録音の高精度版に反映します．\n\n"+Transcript.time((long)example.start)+"　"+example.text)
                            .setNegativeButton("キャンセル",null)
                            .setNeutralButton("却下",(dialog,which)->saveName(k,name,true))
                            .setPositiveButton("名前を反映",(dialog,which)->saveName(k,name,false)).show();
                }).setNegativeButton("閉じる",null).show();
    }

    private void saveName(String id,String name,boolean reject) {
        if (name.codePointCount(0,name.length())>64 || name.codePoints().anyMatch(Character::isISOControl)) {
            Toast.makeText(m,"話者名は改行なしの64文字以内で入力してください",Toast.LENGTH_LONG).show();
            return;
        }
        update(()->{
            synchronized (Edits.class) {
                doc.checkCurrent();
                SharedPreferences.Editor edit=prefs.edit();
                JSONObject data=doc.names(prefs.getString(nameKey(),"{}"));
                if (mac) {
                    JSONObject pending=doc.names(prefs.getString(key+".macCandidates","{}"));
                    JSONObject dismissed=doc.names(prefs.getString(key+".macDismissed","{}"));
                    Edits.decideName(data,pending,dismissed,id,name,reject);
                    edit.putString(key+".macCandidates",doc.packNames(pending))
                            .putString(key+".macDismissed",doc.packNames(dismissed));
                } else if (name.isEmpty()) data.remove(id);
                else data.put(id,name);
                if (!edit.putString(nameKey(),doc.packNames(data)).commit())
                    throw new IOException("Could not save speaker name");
            }
        });
    }
}
