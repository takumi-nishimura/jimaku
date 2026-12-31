package jp.jimaku.mobile;

import java.io.*;
import java.nio.file.*;
import java.util.*;
import org.json.*;
import jimaku.cleanup.JapaneseCleanup;

final class TranscriptHost {
    private final Transcript live = new Transcript((old,next) -> next);
    private final ByteArrayOutputStream notes = new ByteArrayOutputStream();
    private final ByteArrayOutputStream finals = new ByteArrayOutputStream();
    private final Review review = new Review(notes,live);
    private final JapaneseCleanup cleanup;

    TranscriptHost(String config) throws Exception {
        cleanup = new JapaneseCleanup(new JSONObject(Files.readString(Path.of(config))),new JSONObject());
    }

    private void apply(String events) throws Exception {
        live.apply(new JSONArray(events),cleanup,finals,0,review);
    }

    private static void check(boolean ok, String message) {
        if (!ok) throw new AssertionError(message);
    }

    private void test(Path tmp) throws Exception {
        for (int i=0;i<7;i++) {
            apply("[{type:'partial',open:[{start:"+i+",end:"+(i+1)+",text:'断片"+i+"'}]}]");
            check(live.rows.isEmpty() && live.draft.toString().equals("断片"+i),"stacked drafts");
            if (i>0) check(live.alternatives().endsWith("断片"+(i-1)),"pending candidate");
            check(live.hasCandidates()==(i>0),"candidate visibility");
        }
        String word="{start:6,end:7,text:'断片6'}";
        String commit="{type:'commit',words:["+word+"]}";
        String prior=live.alternatives();
        apply("["+commit+",{type:'partial',open:["+word+"]}]");
        check(live.rows.size()==1 && live.draft.length()==0 && live.candidates.size()==6,"commit echo");
        check(live.alternatives().equals(prior),"candidate duplicated on save");
        String repeat="{start:7,end:8,text:'断片6'}";
        apply("[{type:'partial',open:["+word+","+repeat+"],tail:["+repeat+"]}]");
        check(live.draft.toString().equals("断片6"),"open/tail echo or lost repetition");
        apply("["+commit+"]");
        check(live.rows.size()==1 && live.draft.length()>0,"duplicate commit");
        apply("[{type:'commit',words:["+repeat+"]}]");
        check(live.rows.size()==2,"actual repetition");
        apply("[{type:'partial',open:[{start:9,end:13,text:'前半後半'}]}]");
        apply("[{type:'commit',words:[{start:9,end:10,text:'前半'}]}]");
        live.finish(review);
        check(live.candidates.size()==7 && live.alternatives().endsWith("後半"),"missing suffix");
        check(!finals.toString().contains("後半") && live.rows.size()==3,"leaked candidate");
        Files.write(tmp.resolve(Review.FILE),notes.toByteArray());
        List<String> restored=new ArrayList<>();
        Review.restore(tmp.toFile(),restored);
        check(restored.equals(live.candidates),"restore");
        live.reset();
        check(!live.hasCandidates() && live.rows.isEmpty() && live.draft.length()==0,"reset");
    }

    private void hypothesis(int start,int end,String text) throws Exception {
        apply("[{type:'partial',open:[{start:"+start+",end:"+end+",text:'"+text+"'}]}]");
    }

    private void reading() throws Exception {
        hypothesis(0,1,"買えないです。");
        hypothesis(2,3,"言っちゃうから。");
        check(live.draft.toString().equals("買えないです。言っちゃうから。"),"lost earlier sentence");
        hypothesis(2,4,"言っちゃダメだから。");
        hypothesis(5,6,"なるほど");
        hypothesis(7,8,"でも今だから。");
        check(live.draftTime.equals("00:00"),"timestamp moved with the latest partial");
        check(live.draft.toString().equals("買えないです。言っちゃダメだから。なるほど　でも今だから。"),
                "replaced or duplicated provisional speech");
        check(finals.size()==0 && live.rows.isEmpty(),"provisional text committed");
        hypothesis(0,9,"買えないんです。言っちゃダメだから。");
        check(live.draft.toString().equals("買えないんです。言っちゃダメだから。"),"overlapping rewrite");
        apply("[{type:'commit',words:[{start:0,end:9,text:'買えないんです。言っちゃダメだから。'}]}]");
        check(live.rows.size()==1 && live.draft.length()==0 && !finals.toString().contains("なるほど"),
                "stale text after commit");
        hypothesis(10,11,"次の予定です。");
        check(live.draftTime.equals("00:10"),"next paragraph reused previous timestamp");
    }

    private void continuity(Path tmp) throws Exception {
        String intro="次の議題に移りますが、";
        String first="先に見えてしまうと次の手順が変わります";
        String revised="先に寝てしまうと次の手順が変わります";
        hypothesis(0,5,intro+first);
        for (int i=0;i<3;i++) {
            hypothesis(0,6,intro+first);
            hypothesis(2,7,revised);
            check(live.draft.toString().equals(intro+revised),"lost or duplicated prefix");
        }
        apply("[{type:'commit',words:[{start:2,end:7,text:'"+revised+"'}]}]");
        check(live.displayRow(0).endsWith("〔"+intro+"〕"+revised),"prefix placement");
        check(live.candidates.get(0).equals("00:00\n"+intro),"duplicated alternatives");

        String tail="追加の説明を続けます";
        hypothesis(8,13,"次の予定。"+tail);
        hypothesis(8,14,"次の予定。"+tail+"ね");
        apply("[{type:'commit',words:[{start:8,end:10,text:'次の予定。'}]}]");
        check(live.displayRow(1).endsWith("〔"+tail+"ね〕"),"stable suffix");

        String middle="補足事項を確認します";
        hypothesis(15,19,"開始します"+middle+"終了します");
        hypothesis(15,20,"開始します"+middle+"終了します");
        apply("[{type:'commit',words:[{start:15,end:20,text:'開始します終了します。'}]}]");
        check(live.displayRow(2).contains("開始します〔"+middle+"〕終了します"),"interior deletion");
        check(!finals.toString().contains(intro) && !finals.toString().contains(tail)
                && !finals.toString().contains(middle),"unconfirmed text exported");

        apply("[{type:'partial',open:[{start:21,end:23,text:'相談を始めます'}],tail:[{start:24,end:25,text:'追記'}]}]");
        apply("[{type:'commit',words:[{start:21,end:23,text:'相談を始めました'}]}]");
        check(live.candidates.get(3).endsWith("\n追記") && !live.displayRow(3).contains("追記"),"short tail");
        Files.write(tmp.resolve(Review.FILE),notes.toByteArray());
        Transcript restored=new Transcript((a,b)->b);
        restored.rows.addAll(live.rows);
        Review.restore(tmp.toFile(),restored.candidates,restored);
        for (int i=0;i<live.rows.size();i++)
            check(restored.displayRow(i).equals(live.displayRow(i)),"restored position");
        restored.reset();
        restored.rows.add("00:00\n新規");
        check(restored.displayRow(0).equals(restored.rows.get(0)),"stale insert");
    }

    private void recovery(Path tmp) throws Exception {
        try (RandomAccessFile input=new RandomAccessFile(tmp.resolve("gap.pcm").toFile(),"rw")) {
            input.setLength(20*32000);
            input.seek(10*32000);
            String missing="これが抜けた発言です";
            int[] calls={0};
            review.recovery=new Recovery(input,pcm -> {
                check(!Thread.holdsLock(live),"recognition blocked the UI");
                check(pcm.length<=10*32000 && pcm.length>0,"PCM bounds");
                calls[0]++;
                return ("[[{text:'"+missing+"'}]]").getBytes(java.nio.charset.StandardCharsets.UTF_8);
            });
            hypothesis(1,4,missing+"続きの予定です");
            hypothesis(1,5,missing+"続きの予定です");
            apply("[{type:'commit',words:[{start:3,end:6,text:'続きの予定です'}]}]");
            check(input.getFilePointer()==10*32000,"replay moved live audio cursor");
            check(calls[0]==1 && !live.hasCandidates(),"recovered prefix still pending");
            JSONObject first=new JSONObject(finals.toString());
            check(first.getString("source").equals(missing+"続きの予定です")
                    && first.getString("firstPass").equals("続きの予定です")
                    && first.getDouble("start")==1,"prefix not saved");
            check(live.displayRow(0).equals(live.rows.get(0)),"recovered prefix shown twice");
            apply("[{type:'commit',words:[{start:3,end:6,text:'続きの予定です'}]}]");
            check(calls[0]==1 && live.rows.size()==1,"duplicate recovery");

            hypothesis(6,9,"会議の予定"+missing);
            apply("[{type:'commit',words:[{start:6,end:7,text:'会議の予定'}]}]");
            check(live.rows.get(1).endsWith("会議の予定"+missing) && !live.hasCandidates(),"suffix");
            hypothesis(10,14,"始めますよ"+missing+"終わります");
            hypothesis(10,14,"始めますよ"+missing+"終わります");
            input.seek(16*32000);
            apply("[{type:'commit',words:[{start:10,end:14,text:'始めますよ終わります'}]}]");
            check(live.rows.get(2).contains("始めますよ"+missing+"終わります"),"interior");
            hypothesis(14,16,"確認です別の言葉です");
            apply("[{type:'commit',words:[{start:14,end:15,text:'確認です'}]}]");
            check(live.candidates.size()==1 && !live.rows.get(3).contains(missing),"unrelated evidence");

            input.seek(20*32000);
            review.recovery=new Recovery(input,pcm -> new byte[]{'?'});
            hypothesis(16,19,"再確認です"+missing);
            apply("[{type:'commit',words:[{start:16,end:17,text:'再確認です'}]}]");
            check(live.rows.get(4).endsWith("再確認です") && live.candidates.size()==2,"decode fallback");
            int[] unexpected={0};
            review.recovery=new Recovery(input,pcm -> { unexpected[0]++; return null; });
            hypothesis(17,20,"開始です"+missing);
            apply("[{type:'commit',words:[{start:17,end:18,text:'開始です'}]},"
                    +"{type:'partial',open:[{start:18,end:20,text:'"+missing+"'}]}]");
            check(unexpected[0]==0 && live.draft.toString().equals(missing),"premature confirmation");
            live.finish(review);
            String left="来週はどんな予定ですか?";
            String clause="新しい研究の準備を進めていますけれども、";
            String firstPart="前回の報告を振り返りましょう。";
            String before="今後の計画を改めて確認しますが、"+left;
            String finalPart=before.replace("改めて","ちょっと改めて")+"特に明治表現。";
            for (String ending:new String[]{"特に名刺表現","特に明治","特に名刺表現。"}) {
                Review probe=new Review(OutputStream.nullOutputStream(),live);
                JSONArray words=new JSONArray("[{start:50,end:65,text:'ignored'}]");
                probe.partial(words,firstPart+before+clause+"特に明治",0);
                probe.partial(words,firstPart+before+clause+ending,0);
                List<Review.Span> gaps=probe.gaps(51.52,65.72,finalPart,finalPart,false);
                check(gaps.size()==2 && gaps.get(1).text.equals(clause),"lost clause with "+ending);
            }
            String prefix="最初の質問を確認します。";
            String middle="ここが新しい研究の説明です、";
            String prompt="それでは興味は何ですか？";
            String draft=prefix+prompt+middle+"特に名刺表現";
            String raw="それでは今の興味は何ですか？特に明治表現。";
            String[] answers={prefix,middle+"特に名詞表現。","欲しいな俺も。","無関係な回答。"};
            int[] at={0};
            review.recovery=new Recovery(input,pcm ->
                ("[[{text:'"+answers[at[0]++]+"'}]]").getBytes(java.nio.charset.StandardCharsets.UTF_8));
            hypothesis(1,11,draft);
            hypothesis(1,12,draft);
            apply("[{type:'commit',words:[{start:3,end:12,text:'"+raw+"'}]}]");
            String expected=cleanup.apply(prefix+raw.replace("特に",middle+"特に")).text;
            check(live.rows.get(6).endsWith(expected),"prefix and internal gap "+live.rows.get(6));
            hypothesis(12,16,"以上です。俺も。");
            apply("[{type:'commit',words:[{start:12,end:14,text:'以上です。'}]}]");
            check(live.rows.get(7).endsWith("以上です．欲しいな俺も．"),"short verified tail");
            hypothesis(16,20,"次です。私も。");
            apply("[{type:'commit',words:[{start:16,end:18,text:'次です。'}]}]");
            check(at[0]==4 && live.rows.get(8).endsWith("次です．"),"unsupported short tail");
        }
    }

    private void replay(String[] args) throws Exception {
        int frames=0;
        for (int i=2;i<args.length;i++) {
            Path path=Path.of(args[i]);
            double offset=Double.parseDouble(path.getFileName().toString().split("[.]")[0])*.08;
            for (String line:Files.readAllLines(path)) {
                live.apply(new JSONObject(line).getJSONArray("events"),cleanup,finals,offset,review);
                check(live.rows.size()==finals.toString().lines().count(),"extra row at "+frames);
                check(!live.draft.toString().contains("未確定\n"),"stacked candidates at "+frames);
                frames++;
            }
            live.finish(review);
        }
        System.out.printf("frames=%d rows=%d candidates=%d%n",frames,live.rows.size(),live.candidates.size());
        for (byte[] data:new byte[][]{finals.toByteArray(),notes.toByteArray()}) {
            for (byte b:java.security.MessageDigest.getInstance("SHA-256").digest(data))
                System.out.printf("%02x",b);
            System.out.println();
        }
    }

    private static JSONObject twoTurnRow(String text,double change,double end) throws JSONException {
        JSONObject row=new JSONObject("{start:0,turns:[{start:0,speaker:2},{speaker:1}]}");
        row.getJSONArray("turns").getJSONObject(1).put("start",change);
        return row.put("text",text).put("end",end);
    }

    private static void replyOpeners() throws Exception {
        // The nearest preview already includes the reply. A live pin used to
        // leave it on the question even after the saved row was corrected.
        String question="次の実験はいつからですか?";
        String answer="そうですね．来月から始めます．";
        JSONObject row=twoTurnRow(question+answer,2.51,4.83);
        TurnLayout.Timeline timeline=new TurnLayout.Timeline();
        timeline.add(1.95,question);
        timeline.add(2.88,question+"そうですね．");
        timeline.add(3.81,question+"そうですね．来月から．");
        TurnLayout window=new TurnLayout(0,3.81,TurnLayout.read(row).turns);
        check(timeline.resolve(window,question,true).turns.size()==1,"premature break in capped question");
        for (String tail:List.of("そうですね．","そうですね．来月から．",answer)) {
            TurnLayout draft=timeline.resolve(window,question+tail,true);
            check(draft.turns.size()==2 && draft.turns.get(1).cut==question.length(),"reply pinned to question");
        }
        TurnLayout live=timeline.save(row);
        for (TurnLayout layout:List.of(live,TurnLayout.read(row))) {
            check(layout.turns.get(1).cut==question.length(),"committed reply moved");
            check(layout.turns.get(1).speaker==1,"reply speaker changed");
        }

        // A pause after the first word of the reply is not the speaker change.
        String request="資料を共有していただけますか?";
        String reply="もちろん，今すぐ送ります．";
        row=twoTurnRow(request+reply,3.02,4.54);
        timeline=new TurnLayout.Timeline();
        timeline.add(1.95,"資料を共有していただけ．");
        timeline.add(2.88,request+"もちろん．");
        timeline.add(3.81,request+"もちろん，今すぐ．");
        check(timeline.resolve(TurnLayout.read(row),request+"もちろん，今すぐ．",true)
                .turns.get(1).cut==request.length(),"draft split after comma");
        check(timeline.save(row).turns.get(1).cut==request.length()
                && TurnLayout.read(row).turns.get(1).cut==request.length(),"saved split after comma");
        row.getJSONArray("turns").getJSONObject(1).put("start",3.27);
        check(timeline.save(row).turns.get(1).cut==request.length()
                && TurnLayout.read(row).turns.get(1).cut==request.length(),"late decision lost reply opener");
    }

    private static void provisionalReplies() {
        check(TurnLayout.replyStart("大丈夫ですか？はい．")=="大丈夫ですか？".length(),"short answer");
        check(TurnLayout.replyStart("Ready? Yes.")=="Ready? ".length(),"short English answer");
        check(TurnLayout.replyStart("大丈夫ですか？")<0 && TurnLayout.replyStart("次は，こちらです．")<0
                && TurnLayout.replyStart("値は3.14です．")<0 && TurnLayout.replyStart("分かりました．確認しておきます．")<0,
                "unexpected reply probe");

        // A fresh reply can follow an already detected change in the same window.
        String ask="どの案を採用しますか?",pair=ask+"2番目です．";
        String returning=pair+"わかりました";
        TurnLayout two=new TurnLayout(0,3.8,List.of(new TurnLayout.Turn(1,0),
                new TurnLayout.Turn(2,2.5,ask.length())));
        TurnLayout.Timeline timeline=new TurnLayout.Timeline();
        timeline.add(two.end,pair);
        check(timeline.pendingReply(two,pair)<0,"duplicated existing reply");
        timeline.add(two.end,returning+"．");
        check(timeline.pendingReply(two,returning)==pair.length(),"missed returning speaker");
        check(timeline.pendingReply(new TurnLayout(0,3.8,List.of(new TurnLayout.Turn(1,0),
                new TurnLayout.Turn(2,3.5,ask.length()))),returning)<0,"overlapping reply windows");
        timeline.add(two.end,returning+"．もう少し説明します．");
        check(timeline.pendingReply(two,returning)<0,"tested recent audio against stale text");
        String ack=ask+"そうですね．";
        TurnLayout one=new TurnLayout(0,3.8,List.of(new TurnLayout.Turn(1,0)));
        timeline.add(one.end,ack+"だから次には．");
        check(timeline.pendingReply(one,ack)==ask.length(),"trailing stop counted as hidden speech");
    }

    private static void delayedChanges() throws Exception {
        String intro="前回の実験ではこの設定を変更しなくてもいいわけです";
        String ack="そうですね．";
        String first=intro+"ね．";
        String full=first+ack+"だから次は実際に使ってみてどのくらい違うか調べてみましょう．";
        for (boolean sameVoice:List.of(false,true)) {
            JSONObject row=twoTurnRow(full,3.5,6);
            TurnLayout.Timeline timeline=new TurnLayout.Timeline();
            // Same words, different evidence about who said the short sentence.
            timeline.add(2.88,sameVoice?first+ack:intro+"．");
            timeline.add(3.81,first+ack+"だから．");
            int expected=first.length()+(sameVoice?ack.length():0);
            check(timeline.save(row).turns.get(1).cut==expected,"short sentence attributed to wrong turn");
        }

        // A late preview reaches the end of the answer just before the
        // tracker switches. Only the new voice can move the cut back.
        for (int voice:new int[]{0,1,2,3}) {
            JSONObject row=twoTurnRow(full,3.5,6);
            TurnLayout.Timeline timeline=new TurnLayout.Timeline();
            timeline.add(2.46,intro.substring(0,20));
            timeline.add(3.392,first+ack);
            check(timeline.needsCheck(3.5) && !timeline.needsCheck(4.1),"wrong reply check window");
            timeline.checked(3.5,voice);
            check(!timeline.needsCheck(3.5),"repeated reply check");
            timeline.add(4.32,first+ack+"だから次は実際に．");
            int expected=first.length()+(voice==1?0:ack.length());
            TurnLayout partial=new TurnLayout(0,4.32,TurnLayout.read(row).turns);
            check(timeline.resolve(partial,first+ack+"だから次は",true).turns.get(1).cut==expected,
                    "late preview misplaced the reply");
            check(timeline.save(row).turns.get(1).cut==expected
                    && TurnLayout.read(row).turns.get(1).cut==expected,"late preview changed on commit");
            JSONObject revised=twoTurnRow(full.replace(ack,"そうだよね．"),3.5,6);
            check(timeline.save(revised).turns.get(1).cut==first.length()+ack.length(),
                    "stale voice hint applied to revised text");
        }
    }

    private static void missingPunctuation() throws Exception {
        // Punctuation between the question and answer disappeared on commit.
        String left="次の実験を始めるのは来週でしたっけ";
        String right="そうですね来週からの予定です．";
        JSONObject row=twoTurnRow(left+right,1.6,4);
        TurnLayout.Timeline timeline=new TurnLayout.Timeline();
        timeline.resolve(TurnLayout.read(row),left,true);
        timeline.segments(new String[]{left+"?",right});
        check(timeline.save(row).turns.get(1).cut==left.length()
                && TurnLayout.read(row).turns.get(1).cut==left.length(),"lost question boundary");
        check(row.getString("text").equals(left+right),"segment text leaked into transcript");
        timeline=new TurnLayout.Timeline();
        timeline.segments(new String[]{left+"?","別の発話です．"});
        check(timeline.save(row).turns.get(1).cut!=left.length(),"one-sided match forced a cut");

        // A final particle disappears. No part of the old sentence should
        // move to the next speaker while the reply is still hidden.
        left="あらかじめ予定を決めることがあります";
        right="先週の予定について確認します．";
        row=twoTurnRow(left+right,2.8,4.3);
        timeline=new TurnLayout.Timeline();
        timeline.add(2.12,left+"ね．");
        timeline.add(3.25,left+"．");
        TurnLayout partial=new TurnLayout(0,3.25,TurnLayout.read(row).turns);
        check(timeline.resolve(partial,left+"．",true).turns.size()==1,"old words appeared as a reply");
        timeline.add(4.18,left+right);
        partial=new TurnLayout(0,4.18,partial.turns);
        check(timeline.resolve(partial,left+"先週の予定",true).turns.get(1).cut==left.length(),
                "final particle broke the draft boundary");
        timeline.segments(new String[]{left,right});
        check(timeline.save(row).turns.get(1).cut==left.length()
                && TurnLayout.read(row).turns.get(1).cut==left.length(),"unpunctuated boundary moved");
    }

    private static void consecutiveReplies() throws Exception {
        // Both sentence ends are plausible. A short lead-in goes with the
        // answer unless a pre-change observation already includes that answer.
        String prompt="前回の会議で提出しましたよね．";
        String opening="はい，届きました．";
        String middle=opening+"確認済みです．";
        String rest="続いて来週の予定です．";
        String exchange=prompt+middle+rest;
        double change=(prompt.length()+opening.length()*.55)/8;
        JSONObject three=new JSONObject("{start:0,turns:[{start:0,speaker:1},"
                +"{speaker:2},{speaker:1}]}").put("text",exchange).put("end",exchange.length()/8.0);
        three.getJSONArray("turns").getJSONObject(1).put("start",change);
        three.getJSONArray("turns").getJSONObject(2).put("start",(prompt.length()+middle.length())/8.0);
        TurnLayout.Timeline timeline=new TurnLayout.Timeline();
        TurnLayout draft=timeline.resolve(TurnLayout.read(three),exchange,true);
        for (TurnLayout result:List.of(draft,timeline.save(three),TurnLayout.read(three))) {
            check(result.turns.get(1).cut==prompt.length()
                    && result.turns.get(2).cut==prompt.length()+middle.length(),"lead-in lost in A-B-A");
        }
        double later=(prompt.length()+middle.length())/8.0;
        JSONObject row=twoTurnRow(exchange,later,exchange.length()/8.0);
        timeline=new TurnLayout.Timeline();
        timeline.add(later-.1,prompt+middle);
        check(timeline.save(row).turns.get(1).cut==prompt.length()+middle.length(),"old reply moved to next speaker");
    }

    private void speakers() throws Exception {
        String body="予定です．了解です．以上です．";
        JSONObject row=new JSONObject("{start:60,end:72,turns:[{start:60,speaker:1},"
                +"{start:64,speaker:2},{start:68,speaker:1}]}").put("text",body);
        live.append(row);
        TurnLayout layout=live.layouts.get(0);
        List<TurnLayout.Part> parts=layout.parts(body,"01:00");
        check(parts.size()==3 && parts.get(0).continues(1) && !parts.get(1).continues(1)
                && parts.get(1).name.equals("話者 B") && parts.get(1).time.equals("01:04")
                && parts.get(1).from==5 && parts.get(2).from==10 && parts.get(2).speaker==1,"A-B-A");
        check(live.rows.size()==1 && live.displayRow(0).equals("01:00\n"+body),"split leaked into stored row");
        parts=layout.parts("切れ目のない発言","01:00");
        check(parts.size()==3 && parts.get(1).name.equals("話者 B") && parts.get(2).name.equals("話者 A"),
                "unpunctuated A-B-A");
        String plain="あいうえおかきくけこさしすせそ";
        JSONObject pair=new JSONObject("{start:0,end:10,turns:[{start:0,speaker:2},{start:5,speaker:1}]}")
                .put("text",plain);
        TurnLayout.Timeline timeline=new TurnLayout.Timeline();
        timeline.add(4.9,"あいう．");
        TurnLayout original=TurnLayout.read(pair);
        check(timeline.resolve(original,"あいう",true).turns.size()==1,"empty second paragraph");
        parts=timeline.resolve(original,"あいうえお",true).parts("あいうえお","00:00");
        check(parts.size()==2 && parts.get(1).from==3,"partial timestamp");
        timeline.save(pair);
        parts=TurnLayout.read(pair).parts(plain,"00:00");
        check(parts.get(1).from==3 && parts.get(0).name.equals("話者 B")
                && parts.get(1).name.equals("話者 A"),"persisted cut");
        // Preserve a stable draft on screen, but recompute the persisted cut.
        TurnLayout.Timeline revised=new TurnLayout.Timeline();
        String longBody="あいうえおかきくけこさしすせそたちつてと";
        revised.resolve(original,"あいうえおか",true);
        revised.add(5,"あいうえおかきくけこさしすせぞ");
        JSONObject history=new JSONObject(pair.toString()).put("text",longBody);
        TurnLayout committed=revised.save(history);
        check(committed.turns.get(1).cut==3,"live pin lost");
        check(TurnLayout.read(history).turns.get(1).cut==15,"fuzzy prefix not aligned");
        Transcript current=new Transcript((old,next) -> next);
        current.append(history,committed);
        check(current.layouts.get(0).turns.get(1).cut==3 && current.rows.get(0).endsWith(longBody),"live history mix");
        TurnLayout.Timeline shortReply=new TurnLayout.Timeline();
        JSONObject triple=new JSONObject("{start:0,end:10,turns:[{start:0,speaker:1},{start:4,speaker:2},{start:6,speaker:1}]}")
                .put("text",longBody);
        shortReply.add(4,"あいうえおかきくけこ");
        shortReply.add(6,"あいうえおかきくけこさ");
        shortReply.resolve(TurnLayout.read(triple),longBody,true);
        TurnLayout adjusted=shortReply.save(triple);
        for (TurnLayout result:List.of(adjusted,TurnLayout.read(triple))) {
            check(result.turns.size()==3 && result.turns.get(2).cut-result.turns.get(1).cut>=2,"one-character reply");
        }
        TurnLayout.Timeline sparse=new TurnLayout.Timeline();
        triple.put("text","はい");
        sparse.save(triple);
        parts=TurnLayout.read(triple).parts("はい","00:00");
        check(parts.size()==2 && parts.get(1).from==1,"insufficient text for three turns");
        pair.put("text","あ😀い");
        sparse.save(pair);
        check(TurnLayout.read(pair).turns.get(1).cut!=2,"saved surrogate pair");
        check(original.parts("あ😀い","00:00").get(1).from!=2,"surrogate pair");
        check(original.parts("はい．次です","00:00").get(1).from==3,"punctuation");
        check(original.parts("あ","00:00").size()==1,"single character");
        live.reset();
        check(live.layouts.isEmpty() && live.draftLayout==TurnLayout.EMPTY,"label leak");
        live.append(new JSONObject("{start:0,end:1,text:'はい'}"));
        check(live.layouts.isEmpty() && !TurnLayout.EMPTY.parts("はい","00:00").get(0).continues(0),"old recording");
    }

    public static void main(String[] args) throws Exception {
        replyOpeners();
        provisionalReplies();
        delayedChanges();
        missingPunctuation();
        consecutiveReplies();
        new TranscriptHost(args[0]).speakers();
        new TranscriptHost(args[0]).test(Path.of(args[1]));
        new TranscriptHost(args[0]).reading();
        new TranscriptHost(args[0]).continuity(Path.of(args[1]));
        new TranscriptHost(args[0]).recovery(Path.of(args[1]));
        System.out.println("Transcript regression tests passed");
        if (args.length>2) new TranscriptHost(args[0]).replay(args);
    }
}
