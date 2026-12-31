package jp.jimaku.mobile;

import android.app.*;
import android.content.*;
import android.graphics.*;
import android.media.MediaPlayer;
import android.view.*;
import android.widget.*;
import java.io.*;
import java.text.SimpleDateFormat;
import java.util.*;

final class Library {
    final Main m;
    final SharedPreferences prefs;
    File selected;
    private MediaPlayer player;
    private boolean ready;
    private SeekBar seek;
    private Button play;
    private TextView clock;
    private String query="";
    private int generation;

    Library(Main main) {
        m=main;
        prefs=m.getSharedPreferences("library",0);
    }

    static String date(File f,String fmt) {
        return new SimpleDateFormat(fmt,Locale.JAPAN).format(new Date(History.started(f)));
    }

    static String name(File f) {
        return f==null?"録音":date(f,"M月d日　HH:mm")+" の録音";
    }

    private String title(File f) { return prefs.getString(f.getName(),name(f)); }

    private TextView text(String s,int size,boolean bold) {
        TextView v=m.label(s,size,size<15?m.muted:m.ink);
        if (bold) v.setTypeface(Typeface.DEFAULT_BOLD);
        return v;
    }

    private void gap(LinearLayout v,int size) { v.addView(new View(m),1,m.dp(size)); }
    private void stretch(LinearLayout v,View child) {
        v.addView(child,new LinearLayout.LayoutParams(0,-2,1));
    }
    private LinearLayout scroll(LinearLayout panel) {
        ScrollView view=new ScrollView(m);
        LinearLayout rows=m.stack(true);
        view.addView(rows);
        panel.addView(view,new LinearLayout.LayoutParams(-1,0,1));
        return rows;
    }
    private Button tool(String icon,String label,Runnable run) {
        Button b=m.button(icon,m.paper,m.ink);
        b.setTextSize(19);
        b.setContentDescription(label);
        b.setOnClickListener(v->run.run());
        return b;
    }

    private void input(String title,String initial,java.util.function.Consumer<String> save) {
        EditText field=new EditText(m);
        field.setSingleLine();
        field.setText(initial);
        field.selectAll();
        new AlertDialog.Builder(m).setTitle(title).setView(field).setNegativeButton("キャンセル",null)
                .setPositiveButton("決定",(d,i)->save.accept(field.getText().toString().trim())).show();
    }

    void home() {
        close();
        LinearLayout panel=m.stack(true),header=m.stack(false);
        ImageView icon=new ImageView(m);
        icon.setImageResource(R.drawable.mark);
        android.graphics.drawable.GradientDrawable bg=new android.graphics.drawable.GradientDrawable();
        bg.setCornerRadius(m.dp(8)); bg.setColor(0xfff3f3f3);
        icon.setBackground(bg);
        header.addView(icon,m.dp(34),m.dp(34));
        TextView brand=text("jimaku",23,true);
        brand.setLetterSpacing(-.055f);
        brand.setPadding(m.dp(9),0,0,0);
        stretch(header,brand);
        header.addView(tool("辞","個人辞書",()->Terms.show(m)),m.dp(48),m.dp(48));
        header.addView(tool("⌕","録音名で検索",()->input("録音名で検索",query,q->{query=q;home();})),m.dp(48),m.dp(48));
        header.addView(tool("◐","配色を切り替え",m::toggleTheme),m.dp(48),m.dp(48));
        panel.addView(header,-1,-2);
        gap(panel,18);
        LinearLayout actions=m.stack(false);
        stretch(actions,text("録音一覧",23,true));
        Button sync=m.button("Macと同期",m.soft,m.accent);
        sync.setOnClickListener(v->{if(m.sync==null)m.sync=new Sync(m);});
        actions.addView(sync);
        panel.addView(actions,-1,-2);
        gap(panel,12);
        if (!query.isEmpty()) {
            Button clear=m.button(query+"　×",m.soft,m.ink);
            clear.setOnClickListener(v->{query="";home();});
            panel.addView(clear,-1,-2);
        }
        LinearLayout rows=scroll(panel);
        String day="";
        for (File f:History.list(m.getFilesDir(),Meeting.active?Meeting.folder:null)) {
            if (!title(f).toLowerCase(Locale.ROOT).contains(query.toLowerCase(Locale.ROOT))) continue;
            String next=date(f,"yyyy年M月d日");
            if (!day.equals(next)) {
                day=next;
                gap(rows,16);
                rows.addView(text(day,13,true),-1,-2);
            }
            LinearLayout row=m.stack(false);
            row.setPadding(0,m.dp(15),0,m.dp(15));
            row.addView(text(date(f,"HH:mm"),13,false),m.dp(59),-2);
            LinearLayout item=m.stack(true);
            item.addView(text(title(f),16,true),-1,-2);
            gap(item,4);
            String duration=Transcript.time(new File(f,"audio.pcm").length()/32000);
            item.addView(text(duration+"　·　"+(new File(f,"mac.jsonl").isFile()?"高精度版":prefs.getBoolean(f.getName()+".sent",false)?"Macに保存済み":"Mac転送未確認"),13,false),-1,-2);
            stretch(row,item);
            row.addView(text("›",20,false));
            row.setOnClickListener(v->detail(f));
            rows.addView(row,-1,-2);
            m.divider(rows);
        }
        if (day.isEmpty()) {
            gap(rows,65);
            rows.addView(text(query.isEmpty()?"最初の録音を始めましょう":"一致する録音はありません",17,true));
            gap(rows,9);
            if (query.isEmpty()) rows.addView(text("録音と文字起こしは端末に保存されます",13,false));
        }
        Button start=m.button(Meeting.testSource==null?"●　録音を開始":"録音を再生",m.ink,m.paper);
        start.setOnClickListener(v->m.action.performClick());
        gap(panel,10);
        LinearLayout controls=m.stack(false);
        InputLanguage current=InputLanguage.read(prefs.getString("language","auto"));
        Button language=m.button(current.label+" ▾",m.soft,m.ink);
        language.setOnClickListener(v->{
            InputLanguage[] modes=InputLanguage.values();
            String[] labels=new String[modes.length];
            for (int i=0;i<modes.length;i++) labels[i]=modes[i].label;
            new AlertDialog.Builder(m).setTitle("録音の認識言語")
                    .setSingleChoiceItems(labels,current.ordinal(),(d,i)->{
                        prefs.edit().putString("language",modes[i].code).apply();
                        d.dismiss();
                        home();
                    }).setNegativeButton("キャンセル",null).show();
        });
        controls.addView(language,m.dp(112),m.dp(52));
        controls.addView(new View(m),m.dp(10),1);
        stretch(controls,start);
        panel.addView(controls,-1,-2);
        m.mount(panel);
    }

    void detail(File f) { detail(f,new File(f,"mac.jsonl").isFile()); }

    private void detail(File f,boolean mac) {
        close();
        selected=f;
        int token=generation;
        LinearLayout panel=m.stack(true),header=m.stack(false);
        header.addView(tool("‹","録音一覧",this::home),m.dp(48),m.dp(48));
        TextView heading=text("録音詳細",15,true);
        heading.setGravity(Gravity.CENTER);
        stretch(header,heading);
        header.addView(tool("⋯","録音メニュー",()->menu(f)),m.dp(48),m.dp(48));
        panel.addView(header,-1,-2);
        gap(panel,12);
        TextView titleView=text(title(f),21,true);
        titleView.setMaxLines(2);
        titleView.setEllipsize(android.text.TextUtils.TruncateAt.END);
        panel.addView(titleView,-1,-2);
        gap(panel,6);
        LinearLayout info=m.stack(false);
        String duration=Transcript.time(new File(f,"audio.pcm").length()/32000);
        String infoText=prefs.contains(f.getName())?date(f,"M月d日　HH:mm")+"　·　"+duration:"録音時間　"+duration;
        InputLanguage mode=InputLanguage.read(prefs.getString(f.getName()+".language","ja"));
        stretch(info,text(infoText+"　·　"+mode.label,13,false));
        Button send=m.button("Macへ転送",m.paper,m.accent);
        send.setOnClickListener(v->History.send(m,f));
        info.addView(send);
        panel.addView(info,-1,-2);
        m.divider(panel);
        if (new File(f,"mac.jsonl").isFile()) {
            Button version=m.button(mac?"高精度版　⇄　ライブ版を表示":"ライブ版　⇄　高精度版を表示",m.soft,m.accent);
            version.setOnClickListener(v->detail(f,!mac));
            panel.addView(version,-1,-2);
        }
        LinearLayout rows=scroll(panel);
        gap(rows,16);
        TextView body=text("読み込み中…",17,false);
        rows.addView(body,-1,-2);
        gap(rows,24);
        m.divider(panel);
        LinearLayout bar=m.stack(false);
        gap(panel,12);
        play=m.button("▶",m.ink,m.paper);
        play.setContentDescription("再生");
        play.setEnabled(false);
        bar.addView(play,m.dp(48),m.dp(48));
        LinearLayout timeline=m.stack(true);
        Wave waveform=new Wave(m,false);
        seek=waveform;
        seek.setProgressTintList(android.content.res.ColorStateList.valueOf(m.accent));
        seek.setEnabled(false);
        timeline.addView(seek,-1,m.dp(34));
        clock=text("00:00",12,false);
        clock.setGravity(Gravity.CENTER);
        timeline.addView(clock,-1,-2);
        stretch(bar,timeline);
        bar.addView(tool("☆","ブックマーク",()->{if(ready) mark(f,player.getCurrentPosition());}),m.dp(48),m.dp(48));
        panel.addView(bar,-1,-2);
        m.mount(panel);
        new Thread(()->{
            waveform.load(new File(f,"audio.pcm"));
            org.json.JSONObject names=null;
            try { names=new org.json.JSONObject(prefs.getString(f.getName()+".speakers","{}")); }
            catch(org.json.JSONException ignored) {}
            CharSequence value=History.read(f,m.dark,mac,mac?null:names);
            m.runOnUiThread(()->{if (token==generation) body.setText(value);});
        },"history").start();
        prepare(f);
    }

    private void prepare(File f) {
        MediaPlayer p=new MediaPlayer();
        player=p;
        p.setOnErrorListener((v,a,b)->{if (player==v) unavailable();return true;});
        p.setOnPreparedListener(v->{
            if (player!=v) return;
            ready=true;
            play.setEnabled(true);
            seek.setMax(v.getDuration());
            seek.setEnabled(true);
            tick();
        });
        p.setOnCompletionListener(v->{if (player==v) {pause();v.seekTo(0);}});
        play.setOnClickListener(v->{
            if (!ready) return;
            if (p.isPlaying()) pause();
            else {p.start();play.setText("Ⅱ");play.setContentDescription("一時停止");}
        });
        seek.setOnSeekBarChangeListener(new SeekBar.OnSeekBarChangeListener(){
            public void onProgressChanged(SeekBar b,int pos,boolean user) {}
            public void onStartTrackingTouch(SeekBar b) {}
            public void onStopTrackingTouch(SeekBar b) {if (ready) p.seekTo(b.getProgress());}
        });
        try {
            p.setDataSource(new Player(new File(f,"audio.pcm")));
            p.prepareAsync();
        } catch (Exception error) { unavailable(); }
    }

    private void unavailable() {
        ready=false;
        play.setEnabled(false);
        seek.setEnabled(false);
        clock.setText("音声を再生できません");
    }

    void tick() {
        if (!ready || seek.isPressed()) return;
        int pos=player.getCurrentPosition();
        seek.setProgress(pos);
        String value=Transcript.time(pos/1000)+"   /   "+Transcript.time(seek.getMax()/1000);
        if (!value.contentEquals(clock.getText())) clock.setText(value);
    }

    void pause() {
        if (ready) {
            if (player.isPlaying()) player.pause();
            play.setText("▶");
            play.setContentDescription("再生");
        }
    }

    void close() {
        generation++;
        selected=null;
        ready=false;
        if (player!=null) {player.release();player=null;}
    }

    void mark(File f,int pos) {
        String key=f.getName()+".marks";
        Set<String> marks=new HashSet<>(prefs.getStringSet(key,Collections.emptySet()));
        marks.add(String.valueOf(pos/1000));
        prefs.edit().putStringSet(key,marks).apply();
        Toast.makeText(m,Transcript.time(pos/1000)+" にブックマークを追加",Toast.LENGTH_SHORT).show();
    }

    private void confirmDelete(File f) {
        String key=f.getName();
        String warning=prefs.getBoolean(key+".sent",false) ? "" : "Macへの転送は確認できていません．\n";
        AlertDialog dialog=new AlertDialog.Builder(m).setTitle("この端末から録音を削除しますか？")
                .setMessage("「"+title(f)+"」\n"+warning+
                        "音声，文字起こし，ブックマークを削除します．元に戻せません．Macの保存分は残ります．")
                .setNegativeButton("キャンセル",null)
                .setPositiveButton("削除",(d,i)->{
                    if (!f.equals(selected)) return;
                    close();
                    try {
                        RecordingFiles.delete(m.getFilesDir(),f,Meeting.active?Meeting.folder:null);
                        SharedPreferences.Editor edit=prefs.edit().remove(key);
                        for (String k:prefs.getAll().keySet()) if (k.startsWith(key+".")) edit.remove(k);
                        edit.apply();
                        Toast.makeText(m,"端末から録音を削除しました",Toast.LENGTH_SHORT).show();
                    } catch (IOException e) {
                        Toast.makeText(m,"録音の削除を完了できませんでした",Toast.LENGTH_LONG).show();
                    }
                    home();
                }).show();
        dialog.getButton(AlertDialog.BUTTON_POSITIVE).setTextColor(m.dark?0xffff8888:0xffb52222);
    }

    private void menu(File f) {
        List<String> options=new ArrayList<>();
        options.add("録音名を変更");
        options.add("未確定の候補");
        options.add("ライブ版の話者名を変更");
        List<Integer> marks=new ArrayList<>();
        for (String s:prefs.getStringSet(f.getName()+".marks",Collections.emptySet())) marks.add(Integer.valueOf(s));
        Collections.sort(marks);
        for (int sec:marks) options.add("☆　"+Transcript.time(sec));
        options.add("端末から録音を削除");
        new AlertDialog.Builder(m).setItems(options.toArray(new String[0]),(dialog,i)->{
            if (i==0) input("録音名を変更",title(f),s->{
                if (!s.isEmpty()) prefs.edit().putString(f.getName(),s).apply();
                detail(f);
            });
            else if (i==1) {
                List<String> notes=new ArrayList<>();
                try { Review.restore(f,notes); } catch(Exception e) { notes.add("候補を読み込めませんでした"); }
                History.showCandidates(m,notes.isEmpty()?"候補はありません":String.join("\n\n",notes));
            } else if (i==2) {
                input("話者の記号（A〜Z）","A",letter->{
                    if(!letter.matches("[a-zA-Z]"))return;
                    String id=String.valueOf(Character.toUpperCase(letter.charAt(0))-'A'+1);
                    String key=f.getName()+".speakers";
                    try {
                        org.json.JSONObject names=new org.json.JSONObject(prefs.getString(key,"{}"));
                        input("話者名",names.optString(id),name->{
                            try { names.put(id,name.isEmpty()?null:name); }
                            catch(org.json.JSONException ignored) {return;}
                            prefs.edit().putString(key,names.toString()).apply();
                            detail(f,false);
                        });
                    } catch(org.json.JSONException ignored) {}
                });
            } else if (i==options.size()-1) confirmDelete(f);
            else if (ready) player.seekTo(marks.get(i-3)*1000);
        }).show();
    }
}
