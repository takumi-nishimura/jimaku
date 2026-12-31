package jp.jimaku.mobile;

import android.app.*;
import android.net.*;
import android.widget.*;
import java.io.*;
import java.util.*;
import org.json.JSONObject;

final class History {
    static File[] list(File root, File recording) {
        File[] files = root.listFiles(f -> f.isDirectory() && !f.equals(recording)
                && f.getName().matches("meeting-[0-9]{13}") && new File(f,"audio.pcm").length()>0);
        if (files == null) return new File[0];
        Arrays.sort(files,Comparator.reverseOrder());
        return files;
    }

    static long started(File f) { return Long.parseLong(f.getName().substring(8)); }

    static CharSequence read(File folder) { return read(folder,false); }

    static CharSequence read(File folder,boolean dark) {
        return read(folder,dark,false,null);
    }

    static CharSequence read(File folder,boolean dark,boolean mac,org.json.JSONObject names) {
        android.text.SpannableStringBuilder rows=new android.text.SpannableStringBuilder();
        int previous=0;
        try (BufferedReader in=new BufferedReader(new FileReader(new File(folder,mac?"mac.jsonl":"transcript.jsonl")))) {
            String line;
            while ((line=in.readLine())!=null) {
                JSONObject row = new JSONObject(line);
                String body = row.getString("text");
                if (body.isEmpty()) continue;
                TurnText turn=new TurnText(TurnLayout.read(row),Transcript.time((long)row.getDouble("start")),body,previous,false,dark,names);
                if (rows.length()>0) rows.append(turn.continuation?"\n":"\n\n");
                rows.append(turn.text);
                previous=turn.last;
            }
        } catch (Exception e) { rows.append("\n記録が途中で途切れています．"); }
        return rows.length()==0 ? "確定した発話はありません．" : rows;
    }

    static void showCandidates(Activity a, String body) {
        new AlertDialog.Builder(a).setTitle("未確定の候補").setMessage(body)
                .setPositiveButton("閉じる",null).show();
    }

    static void send(Activity a, File folder) {
        Toast.makeText(a,"Macに接続中…",Toast.LENGTH_SHORT).show();
        new Thread(()->{
            boolean ok;
            try { transfer(folder); ok=true; a.getSharedPreferences("library",0).edit().putBoolean(folder.getName()+".sent",true).apply(); }
            catch (IOException e) { ok=false; }
            String message=ok ? "Macに保存しました" : "転送未確認．USB接続とMac側の受信コマンドを確認してください";
            a.runOnUiThread(()->Toast.makeText(a.getApplicationContext(),message,Toast.LENGTH_LONG).show());
        },"export").start();
    }

    static void transfer(File folder) throws IOException {
        File audio=new File(folder,"audio.pcm"), log=new File(folder,"transcript.jsonl");
        try (LocalSocket socket=new LocalSocket()) {
            socket.connect(new LocalSocketAddress("jimaku-receive-v1"));
            if (socket.getPeerCredentials().getUid()!=2000) throw new IOException("Not adb shell");
            socket.setSoTimeout(120000);
            DataOutputStream out=new DataOutputStream(new BufferedOutputStream(socket.getOutputStream()));
            out.writeBytes("JMK1");
            out.writeLong(started(folder));
            out.writeLong(audio.length());
            out.writeLong(log.length());
            byte[] buf = new byte[65536];
            for (File f : new File[]{audio,log}) {
                if (f.length()==0) continue;
                try (InputStream in=new FileInputStream(f)) {
                    int n;
                    while ((n=in.read(buf))!=-1) out.write(buf,0,n);
                }
            }
            out.flush();
            if (socket.getInputStream().read()!=1) throw new IOException("No confirmation");
        }
    }
}
