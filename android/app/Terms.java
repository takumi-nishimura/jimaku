package jp.jimaku.mobile;

import android.app.AlertDialog;
import android.content.Context;
import android.widget.*;
import java.io.*;
import java.nio.file.*;
import java.util.*;
import org.json.JSONObject;
import static java.nio.charset.StandardCharsets.UTF_8;

final class Terms {
    static final int LIMIT=65536;

    static synchronized JSONObject read(Context ctx) throws Exception {
        File f=new File(ctx.getFilesDir(),"terms.json");
        return f.exists()?new JSONObject(new String(Files.readAllBytes(f.toPath()),UTF_8)):new JSONObject();
    }

    static synchronized void save(Context ctx,JSONObject terms) throws Exception {
        byte[] data=terms.toString().getBytes(UTF_8);
        if(data.length>LIMIT || terms.length()>500) throw new IOException("Dictionary too large");
        for(Iterator<String> it=terms.keys();it.hasNext();) {
            String key=it.next();
            if(!(terms.get(key) instanceof String))throw new IOException();
            for(String s:new String[]{key,terms.getString(key)})
                if(!s.matches("[^\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}]{1,96}") || !s.equals(s.strip()))
                    throw new IOException("Invalid term");
        }
        Path file=new File(ctx.getFilesDir(),"terms.json").toPath();
        Path tmp=file.resolveSibling("terms.tmp");
        Files.write(tmp,data);
        Files.move(tmp,file,StandardCopyOption.ATOMIC_MOVE,StandardCopyOption.REPLACE_EXISTING);
    }

    static void show(Main m) {
        try {
            JSONObject terms=read(m);
            List<String> keys=new ArrayList<>(),rows=new ArrayList<>();
            terms.keys().forEachRemaining(keys::add);
            Collections.sort(keys);
            rows.add("＋　用語を追加");
            for(String key:keys)rows.add(key+"　→　"+terms.optString(key));
            new AlertDialog.Builder(m).setTitle("個人辞書").setItems(rows.toArray(new String[0]),
                    (d,i)->edit(m,i==0?null:keys.get(i-1),terms))
                    .setNegativeButton("閉じる",null).show();
        } catch(Exception ex) {Toast.makeText(m,"辞書を開けませんでした",Toast.LENGTH_LONG).show();}
    }

    private static void edit(Main m,String old,JSONObject terms) {
        LinearLayout panel=m.stack(true);
        panel.setPadding(m.dp(22),0,m.dp(22),0);
        EditText key=new EditText(m),value=new EditText(m);
        key.setHint("認識された表記"); value.setHint("表示したい表記");
        key.setSingleLine();value.setSingleLine();
        if(old!=null){key.setText(old);value.setText(terms.optString(old));}
        panel.addView(key);panel.addView(value);
        panel.addView(m.label("次の録音から適用します．Macと同期すると登録先と辞書を共有します．",13,m.muted));
        AlertDialog.Builder builder=new AlertDialog.Builder(m).setTitle(old==null?"用語を追加":"用語を編集")
                .setView(panel).setNegativeButton("キャンセル",(d,i)->show(m)).setPositiveButton("保存",null);
        if(old!=null)builder.setNeutralButton("削除",(d,i)->new AlertDialog.Builder(m)
                .setMessage("「"+old+"」を辞書から削除しますか？")
                .setNegativeButton("キャンセル",(a,b)->show(m)).setPositiveButton("削除",(a,b)->{
                    try {terms.remove(old);save(m,terms);}
                    catch(Exception ex){Toast.makeText(m,"削除できませんでした",Toast.LENGTH_LONG).show();}
                    show(m);
                }).show());
        AlertDialog dialog=builder.show();
        dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(v->{
            String k=key.getText().toString().strip(),s=value.getText().toString().strip();
            if(!k.equals(old)&&terms.has(k)){key.setError("登録済みです");return;}
            if(k.isEmpty()||s.isEmpty()||k.equals(s)){value.setError("異なる表記を入力してください");return;}
            try {
                JSONObject updated=new JSONObject(terms.toString());
                if(old!=null)updated.remove(old);
                updated.put(k,s);
                save(m,updated);
                dialog.dismiss();show(m);
            } catch(Exception ex){value.setError("保存できません．各96文字，合計500件・64 KBまでです");}
        });
    }
}
