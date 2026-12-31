package jp.jimaku.mobile;

import android.media.*;
import java.io.*;
import java.nio.*;

/** Serve a seekable WAV without copying the stored 16 kHz mono PCM. */
final class Player extends MediaDataSource {
    private final RandomAccessFile audio;
    private final byte[] header;
    private final long size;

    Player(File file) throws IOException {
        audio=new RandomAccessFile(file,"r");
        size=audio.length();
        header=ByteBuffer.allocate(44).order(ByteOrder.LITTLE_ENDIAN)
                .putInt(0x46464952).putInt((int)size+36).putInt(0x45564157)
                .putInt(0x20746d66).putInt(16).putShort((short)1).putShort((short)1)
                .putInt(16000).putInt(32000).putShort((short)2).putShort((short)16)
                .putInt(0x61746164).putInt((int)size).array();
    }

    public long getSize() { return size+44; }
    public synchronized void close() throws IOException { audio.close(); }
    public synchronized int readAt(long pos,byte[] dst,int off,int len) throws IOException {
        if (pos>=getSize()) return -1;
        int n=0;
        if (pos<44) {
            n=Math.min(len,44-(int)pos);
            System.arraycopy(header,(int)pos,dst,off,n);
        }
        if (n<len) {
            audio.seek(pos+n-44);
            int read=audio.read(dst,off+n,len-n);
            if (read>0) n+=read;
        }
        return n;
    }
}
