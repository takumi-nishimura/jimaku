package jp.jimaku.mobile;

import android.app.*;
import android.content.*;
import android.content.pm.PackageManager;
import android.graphics.*;
import android.media.projection.*;
import android.os.*;
import android.view.*;
import android.widget.*;
import android.text.*;
import android.text.style.*;
import java.io.*;
import java.util.*;
import org.json.*;
import static android.Manifest.permission.RECORD_AUDIO;

public class Main extends Activity {
    ScrollView scroll;
    LinearLayout page;
    TextView state, draft;
    Button latest, action;
    boolean follow = true, dragging;
    int shown, seen;
    File current;
    CharSequence displayed;
    LinearLayout root,livePanel;
    Library library;
    Sync sync;
    TextView caption;
    Wave wave;
    Button pause,bookmark;
    boolean dark,wasActive;
    int ink,paper,muted,soft,accent,edge;
    String lastStatus="";
    boolean liveVisible() { return root.indexOfChild(livePanel)>=0; }

    LinearLayout stack(boolean vertical) {
        LinearLayout v=new LinearLayout(this);
        v.setOrientation(vertical?LinearLayout.VERTICAL:LinearLayout.HORIZONTAL);
        v.setGravity(vertical?Gravity.CENTER_HORIZONTAL:Gravity.CENTER_VERTICAL);
        return v;
    }

    void divider(LinearLayout parent) {
        View rule=new View(this);
        rule.setBackgroundColor(edge);
        parent.addView(rule,-1,dp(1));
    }

    void mount(View panel) {
        root.removeAllViews();
        root.addView(panel,-1,-1);
    }

    void back() {
        if (liveVisible() && Meeting.active) moveTaskToBack(true);
        else if (library.selected!=null) library.home();
        else finish();
    }

    int dp(int n) { return Math.round(n * getResources().getDisplayMetrics().density); }

    TextView label(String value, int size, int color) {
        TextView v = new TextView(this);
        v.setTextSize(size);
        v.setTextColor(color);
        v.setText(value);
        v.setLineSpacing(0,1.25f);
        return v;
    }

    Button button(String title, int background, int color) {
        Button b = new Button(this);
        b.setStateListAnimator(null);
        b.setElevation(0);
        b.setAllCaps(false);
        b.setMinWidth(0);
        b.setMinimumWidth(0);
        b.setMinHeight(dp(48));
        b.setMinimumHeight(dp(48));
        b.setTextSize(15);
        b.setText(title);
        b.setTextColor(color);
        android.graphics.drawable.GradientDrawable shape = new android.graphics.drawable.GradientDrawable();
        shape.setCornerRadius(dp(26));
        shape.setColor(background);
        b.setBackground(shape);
        b.setPadding(dp(10),0,dp(10),0);
        return b;
    }

    public void onCreate(Bundle bundle) {
        super.onCreate(bundle);
        dark=(getResources().getConfiguration().uiMode & android.content.res.Configuration.UI_MODE_NIGHT_MASK)
                ==android.content.res.Configuration.UI_MODE_NIGHT_YES;
        if (dark) setTheme(android.R.style.Theme_Material_NoActionBar);
        ink=dark?0xffeeeeee:0xff272727;
        paper=dark?0xff191919:0xfffdfdfd;
        soft=dark?0xff292929:0xfff2f2f2;
        muted=dark?0xffaaaaaa:0xff686868;
        edge=dark?0xff393939:0xffe7e7e7;
        accent=dark?0xff73d7c3:0xff006f65;
        root=stack(true);
        root.setBackgroundColor(paper);
        getWindow().setDecorFitsSystemWindows(false);

        root.setOnApplyWindowInsetsListener((v,w) -> {
            Insets in=w.getInsets(WindowInsets.Type.systemBars()|WindowInsets.Type.displayCutout());
            v.setPadding(in.left+dp(22),in.top+dp(6),in.right+dp(22),in.bottom+dp(10));
            return w;
        });
        setContentView(root);
        int bars=WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS|WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS;
        getWindow().getInsetsController().setSystemBarsAppearance(dark?0:bars,bars);
        getOnBackInvokedDispatcher().registerOnBackInvokedCallback(0,this::back);
        library=new Library(this);
        livePanel=stack(true);
        LinearLayout header=stack(false);
        Button down=button("⌄",paper,ink);
        down.setContentDescription("バックグラウンドで録音");
        down.setOnClickListener(v->back());
        header.addView(down,dp(48),dp(48));
        state=label("",14,ink);
        state.setGravity(Gravity.CENTER);
        header.addView(state,new LinearLayout.LayoutParams(0,-2,1));
        Button theme=button("◐",paper,ink);
        theme.setContentDescription("配色を切り替え");
        theme.setOnClickListener(v->toggleTheme());
        header.addView(theme,dp(48),dp(48));
        livePanel.addView(header,-1,-2);
        caption=label("",21,ink);
        caption.setTypeface(Typeface.DEFAULT_BOLD);
        caption.setPadding(0,dp(12),0,dp(14));
        LinearLayout heading=stack(false);
        heading.addView(caption,new LinearLayout.LayoutParams(0,-2,1));
        wave=new Wave(this,true);
        heading.addView(wave,dp(92),dp(30));
        livePanel.addView(heading,-1,-2);
        divider(livePanel);
        scroll = new ScrollView(this);
        page = new LinearLayout(this);
        page.setOrientation(LinearLayout.VERTICAL);
        page.setPadding(0,0,0,dp(20));
        draft = addRow();
        scroll.addView(page);
        livePanel.addView(scroll,new LinearLayout.LayoutParams(-1,0,1));
        latest=button("↓ 最新へ",soft,ink);
        livePanel.addView(latest);
        divider(livePanel);
        LinearLayout footer=stack(false);
        footer.setPadding(0,dp(12),0,0);
        action=button("録音を終了",ink,paper);
        bookmark=button("☆",soft,ink);
        bookmark.setTextSize(22);
        bookmark.setContentDescription("ブックマーク");
        bookmark.setOnClickListener(v->library.mark(Meeting.folder,(int)(Meeting.bytes/32)));
        pause=button("Ⅱ",soft,ink);
        pause.setOnClickListener(v->{
            if (!Meeting.stopping) Meeting.paused=!Meeting.paused;
            refresh();
        });
        footer.addView(bookmark,dp(48),dp(48));
        footer.addView(new View(this),new LinearLayout.LayoutParams(0,1,1));
        footer.addView(action,new LinearLayout.LayoutParams(0,dp(52),5));
        footer.addView(new View(this),new LinearLayout.LayoutParams(0,1,1));
        footer.addView(pause,dp(48),dp(48));
        livePanel.addView(footer,-1,-2);
        scroll.setOnTouchListener((v,e) -> {
            dragging = e.getActionMasked()!=MotionEvent.ACTION_UP && e.getActionMasked()!=MotionEvent.ACTION_CANCEL;
            return false;
        });
        scroll.setOnScrollChangeListener((v,x,y,oldX,oldY) -> {
            if (y < oldY && (dragging || v.canScrollVertically(1))) follow = false;
            if (!v.canScrollVertically(1)) follow = true;
        });
        page.addOnLayoutChangeListener((v,l,t,r,b,ol,ot,or,ob) -> {
            if (b > ob) bottom();
        });
        latest.setOnClickListener(v -> { follow = true; bottom(); });
        action.setOnClickListener(v -> {
            if (Meeting.active) { Meeting.stopping = true; action.setEnabled(false); }
            else if (Meeting.testSource!=null) begin(null);
            else new AlertDialog.Builder(this).setTitle("録音する音声")
                    .setMessage("端末内音声は，録音を許可したアプリの再生音だけが対象です．通話は対象外です．Androidの共有許可が必要ですが，画面は保存しません．")
                    .setNegativeButton("キャンセル",null)
                    .setNeutralButton("マイク",(d,w)->choose(MIC))
                    .setPositiveButton("端末内音声",(d,w)->choose(PLAYBACK)).show();
        });
        if (Meeting.active) mount(livePanel);
        else if (bundle!=null && bundle.containsKey("detail"))
            library.detail(new File(getFilesDir(),bundle.getString("detail")));
        else library.home();
    }

    void toggleTheme() {
        getSystemService(UiModeManager.class).setApplicationNightMode(dark?UiModeManager.MODE_NIGHT_NO:UiModeManager.MODE_NIGHT_YES);
    }

    protected void onSaveInstanceState(Bundle out) {
        super.onSaveInstanceState(out);
        if (library.selected!=null) out.putString("detail",library.selected.getName());
    }

    void bottom() {
        scroll.post(() -> { if (follow && !dragging) scroll.smoothScrollTo(0,Math.max(0,page.getHeight()-scroll.getHeight())); });
    }
    private static final int MIC=1, PLAYBACK=2, SHARE=3;

    private void choose(int mode) {
        if (checkSelfPermission(RECORD_AUDIO)!=PackageManager.PERMISSION_GRANTED) {
            requestPermissions(new String[]{RECORD_AUDIO},mode);
        } else if (mode==PLAYBACK) {
            MediaProjectionManager manager=getSystemService(MediaProjectionManager.class);
            Intent request=Build.VERSION.SDK_INT>=34
                    ? manager.createScreenCaptureIntent(MediaProjectionConfig.createConfigForDefaultDisplay())
                    : manager.createScreenCaptureIntent();
            startActivityForResult(request,SHARE);
        } else if (mode==MIC) begin(null);
    }

    @Override protected void onActivityResult(int request,int result,Intent data) {
        super.onActivityResult(request,result,data);
        if (request==SHARE && result==RESULT_OK && data!=null) begin(data);
    }

    void begin(Intent grant) {
        if (Meeting.active) return;
        action.setEnabled(false);
        Intent service=new Intent(this,Meeting.class);
        if (grant!=null) service.putExtra(Meeting.PLAYBACK_GRANT,grant);
        startForegroundService(service);
    }
    public void onRequestPermissionsResult(int id,String[] permissions,int[] grants) {
        super.onRequestPermissionsResult(id,permissions,grants);
        if (grants.length>0 && grants[0]==PackageManager.PERMISSION_GRANTED) choose(id);
        else Toast.makeText(this,"端末内音声にもAndroidの録音権限が必要です",Toast.LENGTH_LONG).show();
    }

    private TextView addRow() {
        TextView row=label("",17,muted);
        row.setPadding(0,dp(18),0,0);
        row.setVisibility(View.GONE);
        page.addView(row);
        return row;
    }

    private int previousSpeaker;
    private boolean draftHasClock;

    private void render(TurnLayout layout,String time,CharSequence body,boolean commit) {
        // A short turn may get its first speaker match only during the final flush.
        // Keep the visible time line in that case instead of lifting the body.
        boolean keepClock=commit && draftHasClock && draft.getVisibility()==View.VISIBLE;
        TurnText row=new TurnText(layout,time,body,previousSpeaker,keepClock,dark);
        draftHasClock=!commit && !row.continuation;
        draft.setPadding(0,dp(row.continuation?3:18),0,0);
        draft.setText(row.text);
        if (commit) previousSpeaker=row.last;
    }

    void refresh() {
        boolean active=Meeting.active;
        if (active && (!wasActive || current!=Meeting.folder)) {
            library.close();
            mount(livePanel);
            caption.setText(Library.name(Meeting.folder));
        }
        if (!active && wasActive) {
            lastStatus=Meeting.status;
            Toast.makeText(this,Meeting.status,Toast.LENGTH_SHORT).show();
            if (Meeting.folder!=null && new File(Meeting.folder,"audio.pcm").length()>0)
                library.detail(Meeting.folder);
            else library.home();
        }
        wasActive=active;
        if (!active && !liveVisible()) {
            library.tick();
            if (!Meeting.status.equals(lastStatus) && Meeting.status.contains("エラー"))
                Toast.makeText(this,Meeting.status,Toast.LENGTH_LONG).show();
            lastStatus=Meeting.status;
            return;
        }
        if (current != Meeting.folder) {
            current = Meeting.folder;
            page.removeAllViews();
            page.setMinimumHeight(0);
            draft=addRow();
            displayed=null;
            shown = seen = previousSpeaker = 0;
            draftHasClock=false;
            follow = true;
        }
        CharSequence tail;

        synchronized (Meeting.live) {
            while (shown < Meeting.live.rows.size()) {
                // Keep the same view and baseline when the draft becomes final.
                // Retain only enough space to prevent a shorter correction from
                // clamping the current scroll offset.
                if (draft.getVisibility()==View.VISIBLE && scroll.getScrollY()>0)
                    page.setMinimumHeight(scroll.getScrollY()+scroll.getHeight());
                String value=Meeting.live.displayRow(shown++);
                int newline=value.indexOf(10);
                SpannableString row=new SpannableString(value);
                for (int i=value.indexOf('〔'); i>=0; i=value.indexOf('〔',i+1)) {
                    int stop=value.indexOf('〕',i);
                    if (stop<0) break;
                    row.setSpan(new ForegroundColorSpan(0xff796036),i,stop+1,0);
                }
                draft.setTextColor(ink);
                render(Meeting.live.layouts.getOrDefault(shown-1,TurnLayout.EMPTY),
                        value.substring(0,newline),row.subSequence(newline+1,row.length()),true);
                draft.setVisibility(View.VISIBLE);
                draft=addRow();
                displayed=null;
            }
            tail = active ? Meeting.live.draft : shown==0 ?
                (current==null ? "録音を始めると，ここに会話が表示されます．" : "確定した発話はありません．") : "";
            if (tail!=displayed) {
                draft.setVisibility(tail.length()==0 ? View.GONE : View.VISIBLE);
                if (active && tail.length()>0) render(Meeting.live.draftLayout,Meeting.live.draftTime,tail,false);
                else draft.setText(tail);
                displayed=tail;
            }
        }
        if (follow) seen = shown;
        latest.setVisibility(follow ? View.GONE : View.VISIBLE);
        latest.setText(shown==seen ? "↓ 最新へ" : "↓ 最新へ  +" + (shown-seen));
        boolean paused=Meeting.paused;
        wave.push(paused?0:Meeting.level);
        SpannableString status=new SpannableString("●  "+(paused?"一時停止中":Meeting.status)+"   "+Transcript.time(Meeting.bytes/32000));
        status.setSpan(new ForegroundColorSpan(paused?muted:0xffda4343),0,1,0);
        state.setText(status);
        pause.setText(paused?"▶":"Ⅱ");
        pause.setContentDescription(paused?"再開":"一時停止");
        pause.setEnabled(!Meeting.stopping);
        bookmark.setEnabled(!Meeting.stopping);
        action.setText(Meeting.testSource!=null?"■　再生を停止":"■　録音を終了");
        action.setEnabled(!active || !Meeting.stopping);
    }
    final Runnable update = new Runnable() {
        public void run() { refresh(); root.postDelayed(this,150); }
    };
    protected void onStart() { super.onStart(); update.run(); }
    protected void onDestroy() { library.close(); super.onDestroy(); }
    protected void onStop() { if(sync!=null)sync.dismiss(); library.pause(); root.removeCallbacks(update); super.onStop(); }
}
