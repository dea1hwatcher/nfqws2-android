package com.deathwatcher;

import java.io.*;
import java.net.*;
import java.nio.charset.StandardCharsets;
import java.security.SecureRandom;
import java.security.cert.CertificateException;
import java.util.*;
import java.util.concurrent.*;
import javax.net.ssl.*;

/** One app_process per DNS sweep, with one authenticated TLS session per resolver. */
public final class DotProbe {
    private static final String[] NAMES = {"rutracker.org", "rutor.info", "flibusta.is"};
    private static final SecureRandom RANDOM = new SecureRandom();
    private static final int PORT = 853;

    private DotProbe() {}

    // stdin: index, target IP (or -), certificate/SNI name. Only emit complete rows.
    public static void main(String[] args) throws IOException, InterruptedException {
        final SSLSocketFactory factory = (SSLSocketFactory) SSLSocketFactory.getDefault();
        ExecutorService workers = Executors.newFixedThreadPool(8, task -> {
            Thread t = new Thread(task, "DoT");
            t.setDaemon(true);
            return t;
        });
        BufferedReader in = new BufferedReader(new InputStreamReader(System.in, StandardCharsets.UTF_8));
        String line;
        while ((line = in.readLine()) != null) {
            final String[] row = line.split("\t", -1);
            if (row.length != 3 || !row[0].matches("[0-9]+")) continue;
            workers.execute(() -> {
                String[] replies = probe(factory, row[1], row[2], PORT, 3000);
                System.out.println(row[0] + "\t" + summary(replies) + "\t" +
                        NAMES[0] + "=" + replies[0] + "\t" + NAMES[1] + "=" + replies[1] + "\t" + NAMES[2] + "=" + replies[2]);
            });
        }
        workers.shutdown();
        // Name resolution for hostname-only entries can outlive a socket timeout.
        if (!workers.awaitTermination(55, TimeUnit.SECONDS)) workers.shutdownNow();
    }

    static String summary(String[] replies) {
        boolean allAddresses = true;
        boolean identical = true;
        for (String value : replies) {
            allAddresses &= Character.isDigit(value.charAt(0));
            identical &= value.equals(replies[0]);
        }
        if (allAddresses) return "answered";
        return identical ? replies[0] : "partial";
    }

    static String[] probe(SSLSocketFactory factory, String ip, String host, int port, int timeout) {
        String[] result = new String[NAMES.length];
        String failure = "connect";
        try (Socket tcp = new Socket()) {
            tcp.connect(new InetSocketAddress("-".equals(ip) ? host : ip, port), timeout);
            tcp.setSoTimeout(timeout);
            failure = "tls_failed";
            try (SSLSocket tls = (SSLSocket) factory.createSocket(tcp, host, port, true)) {
                tls.setSoTimeout(timeout);
                // The socket factory uses the supplied peer name even for a fixed IP.
                boolean checkAfterHandshake = false;
                try {
                    SSLParameters parameters = tls.getSSLParameters();
                    parameters.setEndpointIdentificationAlgorithm("HTTPS");
                    tls.setSSLParameters(parameters);
                } catch (NoSuchMethodError oldAndroid) {
                    checkAfterHandshake = true;
                }
                tls.startHandshake();
                if (checkAfterHandshake && !HttpsURLConnection.getDefaultHostnameVerifier()
                        .verify(host, tls.getSession())) {
                    throw new SSLPeerUnverifiedException("Hostname mismatch");
                }
                failure = "no_reply";
                exchange(tls.getInputStream(), tls.getOutputStream(), RANDOM.nextInt(65536), result);
            }
        } catch (SocketTimeoutException e) {
            failure = "timeout";
        } catch (ProtocolException e) {
            failure = "invalid";
        } catch (SSLPeerUnverifiedException e) {
            failure = "cert";
        } catch (IOException | RuntimeException e) {
            for (Throwable cause = e; cause != null; cause = cause.getCause()) {
                if (cause instanceof CertificateException || cause instanceof java.security.cert.CertPathValidatorException) {
                    failure = "cert";
                }
                String msg = cause.getMessage();
                if (msg != null && (msg.contains("Trust anchor for certification path not found")
                        || msg.contains("unable to find valid certification path"))) {
                    failure = "no_ca";
                    break;
                }
            }
        }
        for (int i = 0; i < result.length; i++) {
            if (result[i] == null) result[i] = failure;
        }
        return result;
    }

    // RFC 7858 section 3.3: two-byte frame sizes, pipelined questions, unordered replies.
    static void exchange(InputStream input, OutputStream output, int firstId, String[] result)
            throws IOException {
        DataOutputStream out = new DataOutputStream(new BufferedOutputStream(output));
        for (int i = 0; i < NAMES.length; i++) {
            out.writeShort(12 + NAMES[i].length() + 2 + 4);
            out.writeShort(firstId + i);
            out.writeShort(0x0100); // recursion desired
            out.writeShort(1);
            out.writeShort(0);
            out.writeShort(0);
            out.writeShort(0);
            for (String label : NAMES[i].split("\\.")) {
                out.writeByte(label.length());
                out.writeBytes(label);
            }
            out.writeByte(0);
            out.writeShort(1); // A
            out.writeShort(1); // IN
        }
        out.flush();
        DataInputStream in = new DataInputStream(input);
        for (int n = 0; n < NAMES.length; n++) {
            int length = in.readUnsignedShort();
            if (length < 12) throw new ProtocolException();
            byte[] packet = new byte[length];
            in.readFully(packet);
            Message msg = new Message(packet);
            int i = (msg.u16() - firstId) & 0xffff;
            if (i >= result.length || result[i] != null) throw new ProtocolException();
            result[i] = msg.answer(NAMES[i]);
        }
    }

    private static final class Message {
        final byte[] data;
        int pos;

        Message(byte[] data) { this.data = data; }

        int u16() throws ProtocolException {
            if (pos + 2 > data.length) throw new ProtocolException();
            return ((data[pos++] & 255) << 8) | (data[pos++] & 255);
        }

        // Compression pointers must point backwards. Preserve the position after
        // the first pointer while following the suffix elsewhere in the message.
        String name() throws ProtocolException {
            StringBuilder name = new StringBuilder();
            int resume = -1;
            int limit = pos;
            for (int hops = 0; hops < 256 && pos < data.length; hops++) {
                int len = data[pos++] & 255;
                if (len == 0) {
                    if (resume != -1) pos = resume;
                    return name.toString().toLowerCase(Locale.ROOT);
                }
                if ((len & 0xc0) == 0xc0) {
                    if (pos >= data.length) throw new ProtocolException();
                    int ptr = ((len & 63) << 8) | (data[pos++] & 255);
                    if (ptr < 12 || ptr >= limit) throw new ProtocolException();
                    if (resume == -1) resume = pos;
                    pos = limit = ptr;
                    continue;
                }
                if (len > 63 || pos + len > data.length) throw new ProtocolException();
                if (name.length() != 0) name.append('.');
                for (int j = 0; j < len; j++) {
                    int ch = data[pos++] & 255;
                    if (ch <= 32 || ch >= 127 || ch == '.') throw new ProtocolException();
                    name.append((char) ch);
                }
                if (name.length() > 253) throw new ProtocolException();
            }
            throw new ProtocolException();
        }

        String answer(String host) throws ProtocolException {
            int flags = u16();
            if ((flags & 0xfa40) != 0x8000 || u16() != 1) throw new ProtocolException();
            int answers = u16(), authority = u16(), additional = u16();
            if (!host.equals(name()) || u16() != 1 || u16() != 1) throw new ProtocolException();
            int rcode = flags & 15;
            Map<String, String> aliases = new HashMap<>();
            Map<String, StringBuilder> addresses = new HashMap<>();
            for (int i = 0; i < answers + authority + additional; i++) {
                String owner = name();
                int type = u16(), cls = u16();
                int ttlHigh = u16();
                u16();
                int rdlength = u16();
                int end = pos + rdlength;
                if (end > data.length) throw new ProtocolException();
                if (i < answers && cls == 1 && type == 1) {
                    if (end != pos + 4) throw new ProtocolException();
                    StringBuilder ips = addresses.get(owner);
                    if (ips == null) {
                        ips = new StringBuilder();
                        addresses.put(owner, ips);
                    }
                    if (ips.length() != 0) ips.append(',');
                    for (int j = 0; j < 4; j++) {
                        if (j != 0) ips.append('.');
                        ips.append(data[pos++] & 255);
                    }
                } else if (i < answers && cls == 1 && type == 5) {
                    String target = name();
                    if (pos != end) throw new ProtocolException();
                    aliases.put(owner, target);
                } else if (i >= answers + authority && type == 41) {
                    rcode |= (ttlHigh >>> 8) << 4;
                }
                pos = end;
            }
            if (pos != data.length) throw new ProtocolException();
            switch (rcode) {
                case 0: break;
                case 2: return "servfail";
                case 3: return "nxdomain";
                case 5: return "refused";
                default: return "rcode" + rcode;
            }
            for (int i = 0; i <= aliases.size(); i++) {
                if (addresses.containsKey(host)) return addresses.get(host).toString();
                if (!aliases.containsKey(host)) return "nodata";
                host = aliases.get(host);
            }
            throw new ProtocolException();
        }
    }
}
