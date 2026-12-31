package jp.jimaku.mobile;

import android.app.AlertDialog;
import android.content.*;
import android.graphics.Bitmap;
import android.net.nsd.*;
import android.security.keystore.*;
import android.view.*;
import android.widget.*;
import com.google.zxing.*;
import com.google.zxing.common.BitMatrix;
import java.io.*;
import java.net.*;
import java.nio.file.*;
import java.security.*;
import java.util.*;
import java.util.concurrent.*;
import javax.net.ssl.*;
import org.json.*;
import static java.nio.charset.StandardCharsets.UTF_8;

/** A single foreground-only, authenticated HTTPS session. No arbitrary file paths. */
final class Sync implements AutoCloseable {
    private final Main m;
    private final SharedPreferences prefs;
    private final NsdManager nsd;
    private final TextView state,peer,address,summary;
    private int received;
    private final ImageView qr;
    private final AlertDialog dialog;
    private AlertDialog prompt;
    private volatile boolean closed;
    private volatile SSLServerSocket listener;
    private volatile Socket socket;
    private volatile String ticket=secret();
    private String fingerprint;
    private final Map<String,File> files=new HashMap<>();
    private final Map<String,String> hashes=new HashMap<>();
    private final NsdManager.RegistrationListener registration=new NsdManager.RegistrationListener() {
        public void onRegistrationFailed(NsdServiceInfo i,int code) { status("自動検出できません．接続先を指定してください"); }
        public void onServiceRegistered(NsdServiceInfo i) {}
        public void onServiceUnregistered(NsdServiceInfo i) {}
        public void onUnregistrationFailed(NsdServiceInfo i,int code) {}
    };

    Sync(Main main) {
        m=main;
        prefs=m.library.prefs;
        nsd=m.getSystemService(NsdManager.class);
        LinearLayout panel=m.stack(true);
        panel.setPadding(m.dp(16),m.dp(8),m.dp(16),m.dp(8));
        peer=m.label("",15,m.ink);
        state=m.label("準備中…",15,m.accent);
        address=m.label("",13,m.muted);
        qr=new ImageView(m);
        panel.addView(peer);
        summary=m.label("",14,m.muted);
        panel.addView(summary);
        updateSummary();
        panel.addView(qr,m.dp(180),m.dp(180));
        panel.addView(address);
        panel.addView(m.label("Macで ./jimaku sync を実行\n録音・修正履歴・個人辞書を同期します",14,m.ink));
        panel.addView(state);
        ScrollView scroll=new ScrollView(m);
        scroll.addView(panel);
        dialog=new AlertDialog.Builder(m).setTitle("Macと同期").setView(scroll)
                .setNegativeButton("閉じる",null).setNeutralButton("登録解除",null).create();
        dialog.setOnDismissListener(d->{close();m.sync=null;if(!m.isFinishing() && !m.isDestroyed())m.library.home();});
        dialog.show();
        dialog.getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON|WindowManager.LayoutParams.FLAG_SECURE);
        dialog.getButton(-3).setOnClickListener(v->new AlertDialog.Builder(m).setMessage("登録したMacのアクセスを解除しますか？")
            .setNegativeButton("キャンセル",null).setPositiveButton("解除",(d,i)->{
                close();
                prefs.edit().remove("token").remove("peer").apply();
                dialog.dismiss();
            }).show());
        updatePeer();
        new Thread(this::serve,"jimaku-sync").start();
    }

    private void updateSummary() {
        long bytes=0;
        int count=0;
        for(File f:History.list(m.getFilesDir(),Meeting.folder!=null && Meeting.active?Meeting.folder:null)) {
            if (prefs.getBoolean(f.getName()+".sent",false)) continue;
            count++;
            bytes+=new File(f,"audio.pcm").length();
        }
        long last=prefs.getLong("lastSync",0);
        summary.setText(String.format(Locale.JAPAN,"未転送 %d 件　%.1f MB　受信 %d 件",count,bytes/1e6,received)
                +(last==0?"":"\n最終同期　"+android.text.format.DateFormat.format("MM/dd HH:mm",last)));
    }

    private void updatePeer() {
        String name=prefs.getString("peer","");
        peer.setText(name.isEmpty()?"初回ペアリング":name);
        qr.setVisibility(name.isEmpty()?View.VISIBLE:View.GONE);
        dialog.getButton(-3).setVisibility(name.isEmpty()?View.GONE:View.VISIBLE);
    }

    void dismiss() { dialog.dismiss(); }
    public synchronized void close() {
        closed=true;
        if (prompt!=null) prompt.dismiss();
        try { nsd.unregisterService(registration); } catch (RuntimeException ignored) {}
        disconnect();
    }
    private void disconnect() {
        try { if(listener!=null)listener.close(); } catch(IOException ignored) {}
        try { if(socket!=null)socket.close(); } catch(IOException ignored) {}
    }
    private void status(String text) { m.runOnUiThread(()->{if(!closed)state.setText(text);}); }
    private static String hex(byte[] bytes) {
        StringBuilder s=new StringBuilder();
        for(byte b:bytes)s.append(String.format(Locale.ROOT,"%02x",b&255));
        return s.toString();
    }
    private static String secret() {
        byte[] bytes=new byte[32];
        new SecureRandom().nextBytes(bytes);
        return hex(bytes);
    }
    private SSLServerSocket open() throws Exception {
        String alias="jimaku-sync-tls-v2";
        KeyStore ks=KeyStore.getInstance("AndroidKeyStore");
        ks.load(null);
        if(!ks.containsAlias(alias)) {
            KeyPairGenerator g=KeyPairGenerator.getInstance("EC","AndroidKeyStore");
            g.initialize(new KeyGenParameterSpec.Builder(alias,KeyProperties.PURPOSE_SIGN|KeyProperties.PURPOSE_VERIFY)
                    .setDigests(KeyProperties.DIGEST_NONE,KeyProperties.DIGEST_SHA256,KeyProperties.DIGEST_SHA384,KeyProperties.DIGEST_SHA512).build());
            g.generateKeyPair();
        }
        fingerprint=hex(MessageDigest.getInstance("SHA-256").digest(ks.getCertificate(alias).getEncoded()));
        KeyManagerFactory km=KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm());
        km.init(ks,null);
        SSLContext tls=SSLContext.getInstance("TLS");
        tls.init(km.getKeyManagers(),null,null);
        SSLServerSocket server=(SSLServerSocket)tls.getServerSocketFactory().createServerSocket(0,4);
        server.setEnabledProtocols(new String[]{"TLSv1.3","TLSv1.2"});
        return server;
    }

    private void serve() {
        try {
            listener=open();
            if(closed)return;
            int port=listener.getLocalPort();
            NsdServiceInfo info=new NsdServiceInfo();
            info.setServiceName("Jimaku-"+fingerprint.substring(0,8));
            info.setServiceType("_jimaku._tcp.");
            info.setPort(port);
            StringBuilder hosts=new StringBuilder();
            for(NetworkInterface net:Collections.list(NetworkInterface.getNetworkInterfaces()))
                for(InetAddress ip:Collections.list(net.getInetAddresses()))
                    if(ip instanceof Inet4Address && !ip.isLoopbackAddress()) hosts.append(ip.getHostAddress()).append(":").append(port).append("\n");
            BitMatrix code=new MultiFormatWriter().encode("jimaku:1:"+fingerprint+":"+ticket,BarcodeFormat.QR_CODE,480,480);
            Bitmap bitmap=Bitmap.createBitmap(480,480,Bitmap.Config.RGB_565);
            for(int y=0;y<480;y++)for(int x=0;x<480;x++)bitmap.setPixel(x,y,code.get(x,y)?0xff000000:0xffffffff);
            m.runOnUiThread(()->{
                if(closed)return;
                qr.setImageBitmap(bitmap);
                address.setText(hosts.toString());
                try {nsd.registerService(info,NsdManager.PROTOCOL_DNS_SD,registration);}
                catch(RuntimeException e){status("接続先を指定してください");}
            });
            status("同期待機中");
            while(!closed) {
                try(Socket client=listener.accept()) {
                    socket=client;
                    if(closed)return;
                    client.setSoTimeout(10000);
                    handle(new BufferedInputStream(client.getInputStream()),client.getOutputStream());
                } catch(Exception e) {
                    if(!closed)status("通信が中断されました．再試行できます");
                } finally {socket=null;}
            }
        } catch(Exception e) {status("同期を開始できませんでした");}
        finally {disconnect();}
    }

    private static String line(InputStream in) throws IOException {
        StringBuilder s=new StringBuilder();
        while(s.length()<2048) {
            int b=in.read();
            if(b<0)throw new EOFException();
            if(b==10)return s.toString().trim();
            s.append((char)b);
        }
        throw new IOException();
    }
    private static void headers(OutputStream out,int code,long n) throws IOException {
        out.write(("HTTP/1.1 "+code+" Response\r\nContent-Length: "+n+"\r\nConnection: close\r\n\r\n").getBytes(UTF_8));
    }
    private static void reply(OutputStream out,int code,String text) throws IOException {
        byte[] data=text.getBytes(UTF_8);
        headers(out,code,data.length);
        out.write(data);
    }

    private void pair(JSONObject request,OutputStream out) throws Exception {
        if(prefs.contains("token")) {reply(out,403,"");return;}
        String name=request.getString("name").replaceAll("[^a-zA-Z0-9._-]","_");
        String nonce=request.getString("nonce");
        if(name.length()>64 || !nonce.matches("[0-9a-f]{64}"))throw new IOException();
        String code=hex(MessageDigest.getInstance("SHA-256").digest((fingerprint+nonce).getBytes(UTF_8))).substring(0,12);
        boolean scanned=ticket.equals(request.optString("ticket"));
        CountDownLatch latch=new CountDownLatch(1);
        boolean[] approved={false};
        m.runOnUiThread(()->{
            if(closed)return;
            prompt=new AlertDialog.Builder(m).setTitle("Macを登録")
                    .setMessage(name+" に保存済みの全録音と修正履歴へのアクセス，個人辞書の同期を許可しますか？\n"+(scanned?"QRコード確認済み":"Macと同じ番号か確認してください\n"+code))
                    .setNegativeButton("拒否",null).setPositiveButton("許可",(d,i)->approved[0]=true)
                    .setOnDismissListener(d->latch.countDown()).show();
        });
        boolean allowed=latch.await(60,TimeUnit.SECONDS) && approved[0];
        m.runOnUiThread(()->{if(prompt!=null)prompt.dismiss();});
        if(closed || !allowed){reply(out,403,"");return;}
        String token=secret();
        synchronized(this) {
            if(closed)return;
            if(!prefs.edit().putString("token",token).putString("peer",name).commit())throw new IOException();
        }
        ticket=secret();
        m.runOnUiThread(this::updatePeer);
        reply(out,200,token);
    }
    private static byte[] edits(File f) throws IOException {
        File file=new File(f,"edits.json");
        if(Files.notExists(file.toPath(),LinkOption.NOFOLLOW_LINKS)) return new byte[0];
        if(!Files.isRegularFile(file.toPath(),LinkOption.NOFOLLOW_LINKS)
                || file.length()==0 || file.length()>Edits.LIMIT) throw new IOException();
        return Files.readAllBytes(file.toPath());
    }

    private JSONObject names(String key,String suffix,String base) throws JSONException {
        return Edits.macNames(prefs.getString(key+suffix,"{}"),base);
    }

    // A suggestion is never written to the confirmed names map.
    private void candidates(File folder,String base,JSONObject request,OutputStream out) throws Exception {
        String key=folder.getName();
        byte[] history=edits(folder);
        String hash=history.length==0?"":hex(MessageDigest.getInstance("SHA-256").digest(history));
        if(!base.matches("[0-9a-f]{64}") || !base.equals(Edits.macHash(folder))
                || !hash.equals(request.getString("edits"))) {
            reply(out,409,"");
            return;
        }
        JSONObject confirmed=names(key,".macSpeakers",base), dismissed=names(key,".macDismissed",base);
        JSONObject proposed=request.getJSONObject("names"), pending=new JSONObject();
        for(Iterator<String> it=proposed.keys();it.hasNext();) {
            String id=it.next();
            String name=proposed.getString(id);
            if(!id.matches("[1-9]|1[0-9]|2[0-6]") || name.isBlank() || name.codePointCount(0,name.length())>64
                    || name.codePoints().anyMatch(Character::isISOControl)) {
                reply(out,400,"");
                return;
            }
            if(!confirmed.has(id) && !Edits.isDismissed(dismissed,id,name)) pending.put(id,name);
        }
        String value=new JSONObject().put("base",base).put("names",pending).toString();
        if(!prefs.edit().putString(key+".macCandidates",value).commit()) throw new IOException();
        reply(out,200,Integer.toString(pending.length()));
    }

    private JSONObject describe(File f) throws Exception {
        String id=f.getName().substring(8);
        File pcm=new File(f,"audio.pcm"),log=new File(f,"transcript.jsonl");
        String hash=hashes.get(id);
        if(hash==null) {
            MessageDigest digest=MessageDigest.getInstance("SHA-256");
            byte[] data=new byte[65536];
            for(File part:new File[]{pcm,log}) {
                try(InputStream in=new FileInputStream(part)) {
                    for(int n;(n=in.read(data))!=-1;) {
                        if(closed) throw new IOException();
                        digest.update(data,0,n);
                    }
                }
            }
            hash=hex(digest.digest());
            hashes.put(id,hash);
        }
        files.put(id,f);
        String key=f.getName();
        byte[] history=edits(f);
        String result=Edits.macHash(f);
        return new JSONObject().put("id",id).put("hash",hash).put("size",pcm.length()).put("log",log.length())
                .put("edits",history.length==0?"":hex(MessageDigest.getInstance("SHA-256").digest(history)))
                .put("language",prefs.getString(key+".language","ja"))
                .put("title",prefs.getString(key,Library.name(f)))
                .put("marks",new JSONArray(prefs.getStringSet(key+".marks",Collections.emptySet())))
                .put("speakers",new JSONObject(prefs.getString(key+".speakers","{}")))
                .put("macSpeakers",names(key,".macSpeakers",result))
                .put("speakerSuggestions",1)
                .put("result",result);
    }

    private void handle(InputStream in,OutputStream out) throws Exception {
        String[] first=line(in).split(" ");
        if(first.length!=3)throw new IOException();
        int size=0;
        String auth="";
        for(int i=0;;i++) {
            if(i>32)throw new IOException();
            String h=line(in);
            if(h.isEmpty())break;
            if(h.startsWith("Authorization: Bearer ")) auth=h.substring(22);
            if(h.startsWith("Content-Length: "))size=Integer.parseInt(h.substring(16));
        }
        String path=first[1];
        if(path.equals("/hello")) {reply(out,200,"jimaku");return;}
        if(path.equals("/pair") && size>0 && size<=1024) {
            byte[] data=new byte[size];
            new DataInputStream(in).readFully(data);
            pair(new JSONObject(new String(data,UTF_8)),out);
            return;
        }
        String token=prefs.getString("token",null);
        if(token==null || !MessageDigest.isEqual(token.getBytes(UTF_8),auth.getBytes(UTF_8))) {
            reply(out,403,"");return;
        }
        if(path.equals("/terms")) {
            synchronized(Terms.class) {
                String current=Terms.read(m).toString();
                if(first[0].equals("GET")) {reply(out,200,current);return;}
                if(!first[0].equals("POST") || size<=0 || size>Terms.LIMIT*3){reply(out,400,"");return;}
                byte[] data=new byte[size];
                new DataInputStream(in).readFully(data);
                JSONObject request=new JSONObject(new String(data,UTF_8));
                if(!current.equals(request.getString("before"))){reply(out,409,"");return;}
                Terms.save(m,request.getJSONObject("after"));
                reply(out,200,"ok");
            }
            return;
        }
        if(path.equals("/finish")) {
            prefs.edit().putLong("lastSync",System.currentTimeMillis()).apply();
            m.runOnUiThread(this::updateSummary);
            status("転送完了");
            reply(out,200,"ok");
            return;
        }
        if(path.equals("/list")) {
            JSONArray rows=new JSONArray();
            for(File f:History.list(m.getFilesDir(),Meeting.active?Meeting.folder:null))
                if(new File(f,"transcript.jsonl").isFile()) rows.put(describe(f));
            status("録音 "+rows.length()+" 件を確認");
            reply(out,200,rows.toString());
            return;
        }
        String[] parts=path.split("/");
        if(parts.length<3 || !files.containsKey(parts[2])) {reply(out,404,"");return;}
        File f=files.get(parts[2]);
        if(parts[1].equals("get")) {
            long done=0,total=new File(f,"audio.pcm").length()+new File(f,"transcript.jsonl").length();
            headers(out,200,total);
            byte[] data=new byte[65536];
            int last=-1;
            for(String file:new String[]{"audio.pcm","transcript.jsonl"}) {
                try(InputStream input=new FileInputStream(new File(f,file))) {
                    for(int n;(n=input.read(data))!=-1;) {
                        out.write(data,0,n);
                        done+=n;
                        int percent=(int)(100*done/total);
                        if(percent!=last)status("転送中　"+percent+"%");
                        last=percent;
                    }
                }
            }
            return;
        }
        if(parts.length<4 || !parts[3].equals(hashes.get(parts[2]))) {reply(out,409,"");return;}
        if(parts[1].equals("candidates") && parts.length==5 && first[0].equals("POST") && size>0 && size<=16384) {
            byte[] data=new byte[size];
            new DataInputStream(in).readFully(data);
            synchronized(Edits.class) {
                candidates(f,parts[4],new JSONObject(new String(data,UTF_8)),out);
            }
            return;
        }
        if(parts[1].equals("edits") && parts.length==5 && first[0].equals("GET")) {
            byte[] history=edits(f);
            if(history.length==0 || !hex(MessageDigest.getInstance("SHA-256").digest(history)).equals(parts[4])) {
                reply(out,409,"");
                return;
            }
            headers(out,200,history.length);
            out.write(history);
            return;
        } else if(parts[1].equals("ack")) {
            prefs.edit().putBoolean(f.getName()+".sent",true).apply();
            status("Macに保存済み　"+Library.name(f));
        } else if(parts[1].equals("result") && parts.length==5 && size>0 && size<=32*1024*1024) {
            File tmp=File.createTempFile("mac-",".tmp",f);
            try {
                MessageDigest digest=MessageDigest.getInstance("SHA-256");
                try(OutputStream file=new DigestOutputStream(new FileOutputStream(tmp),digest)) {
                    byte[] b=new byte[65536];
                    while(size>0) {
                        int n=in.read(b,0,Math.min(size,b.length));
                        if(n<0)throw new EOFException();
                        file.write(b,0,n);
                        size-=n;
                    }
                }
                if(!hex(digest.digest()).equals(parts[4]))throw new IOException();
                try(BufferedReader r=new BufferedReader(new FileReader(tmp))) {
                    String line;
                    while((line=r.readLine())!=null) {
                        JSONObject row=new JSONObject(line);
                        row.getString("text");
                        row.getDouble("start");
                        TurnLayout.read(row);
                    }
                }
                // Older Mac clients also need to respect the user's corrections.
                synchronized(Edits.class) {
                    String key=f.getName();
                    // A crash can leave the preference cache behind the atomic file replacement.
                    String current=Edits.macHash(f);
                    if(parts[4].equals(current)) { reply(out,200,"ok"); return; }
                    if(Edits.hasActiveMac(f) || names(key,".macSpeakers",current).length()>0) {
                        status("高精度版に手修正があるため更新を保留しました");
                        reply(out,409,"");
                        return;
                    }
                    Files.move(tmp.toPath(),new File(f,"mac.jsonl").toPath(),StandardCopyOption.ATOMIC_MOVE);
                    prefs.edit().remove(key+".result").remove(key+".macCandidates")
                            .remove(key+".macSpeakers").remove(key+".macDismissed").apply();
                }
                m.runOnUiThread(()->{received++;updateSummary();});
                status("高精度版を受信しました");
            } finally {tmp.delete();}
        } else {reply(out,400,"");return;}
        reply(out,200,"ok");
    }
}
