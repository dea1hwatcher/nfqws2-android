package com.deathwatcher;

import java.io.*;
import java.net.*;
import java.nio.charset.StandardCharsets;
import java.security.KeyStore;
import java.util.Arrays;
import javax.net.ssl.*;

public final class DotProbeTest {
    private static int checks;

    private static void check(boolean ok, String message) {
        if (!ok) throw new AssertionError(message);
        checks++;
    }

    private static byte[][] questions(InputStream input) throws IOException {
        DataInputStream in = new DataInputStream(input);
        byte[][] queries = new byte[3][];
        String[] names = {"rutracker.org", "rutor.info", "flibusta.is"};
        for (int i = 0; i < queries.length; i++) {
            byte[] q = new byte[in.readUnsignedShort()];
            in.readFully(q);
            String name = new String(q, 13, names[i].length(), StandardCharsets.US_ASCII)
                    .replace((char) 3, '.').replace((char) 4, '.').replace((char) 2, '.');
            if (!name.equals(names[i]) || q[2] != 1 || q[5] != 1 ||
                    q[q.length - 1] != 1 || q[q.length - 3] != 1)
                throw new AssertionError("incorrect A/IN question " + i);
            queries[i] = q;
        }
        return queries;
    }

    private static byte[] reply(byte[] q, String mode) throws IOException {
        byte[] response = q.clone();
        response[2] = (byte) 0x81;
        response[3] = (byte) 0x80;
        switch (mode) {
            case "nxdomain": response[3] |= 3; return response;
            case "servfail": response[3] |= 2; return response;
            case "refused": response[3] |= 5; return response;
            case "nodata": return response;
            case "mismatch": response[13] = 'x'; break;
            case "wrongId": response[0] ^= 0x40; break;
            case "wrongType": response[q.length - 3] = 28; break;
            case "wrongClass": response[q.length - 1] = 3; break;
            case "query": response[2] = 1; break;
            case "truncated": response[2] |= 2; break;
        }
        boolean alias = mode.equals("alias");
        response[7] = (byte) (alias ? 2 : 1);
        ByteArrayOutputStream buf = new ByteArrayOutputStream();
        DataOutputStream out = new DataOutputStream(buf);
        out.write(response);
        int target = 12;
        if (alias) {
            out.writeShort(0xc00c);
            out.writeShort(5);
            out.writeShort(1);
            out.writeInt(90);
            out.writeShort(6);
            target = buf.size();
            out.writeByte(3);
            out.writeBytes("www");
            out.writeShort(0xc00c);
        }
        if (mode.equals("loop")) target = buf.size();
        if (mode.equals("unrelated")) target = q.length - 5;
        out.writeShort(0xc000 | target);
        out.writeShort(1);
        out.writeShort(1);
        out.writeInt(120);
        out.writeShort(mode.equals("overrun") ? 8 : 4);
        out.write(new byte[]{(byte)192, 0, 2, (byte)(alias ? 2 : 1)});
        return buf.toByteArray();
    }

    private static void send(OutputStream stream, byte[] q, String mode) throws IOException {
        DataOutputStream out = new DataOutputStream(stream);
        byte[] reply = reply(q, mode);
        out.writeShort(reply.length);
        out.write(reply);
        out.flush();
    }

    private static void codecTests() throws IOException {
        ByteArrayOutputStream requests = new ByteArrayOutputStream();
        try {
            DotProbe.exchange(new ByteArrayInputStream(new byte[0]), requests, 65535, new String[3]);
            throw new AssertionError("missing DoT response");
        } catch (EOFException expected) {}
        byte[][] q = questions(new ByteArrayInputStream(requests.toByteArray()));
        for (String mode : new String[]{"mismatch", "wrongId", "wrongType", "wrongClass",
                "query", "truncated", "loop", "overrun", "duplicate"}) {
            ByteArrayOutputStream response = new ByteArrayOutputStream();
            send(response, q[0], mode);
            send(response, mode.equals("duplicate") ? q[0] : q[1], "ok");
            send(response, q[2], "ok");
            try {
                DotProbe.exchange(new ByteArrayInputStream(response.toByteArray()),
                        new ByteArrayOutputStream(), 65535, new String[3]);
                throw new AssertionError("accepted " + mode);
            } catch (ProtocolException expected) {
                checks++;
            }
        }
        for (String mode : new String[]{"nxdomain", "servfail", "refused", "nodata", "unrelated"}) {
            ByteArrayOutputStream response = new ByteArrayOutputStream();
            for (int i = 2; i >= 0; i--) send(response, q[i], mode);
            String[] values = new String[3];
            DotProbe.exchange(new ByteArrayInputStream(response.toByteArray()),
                    new ByteArrayOutputStream(), 65535, values);
            check(DotProbe.summary(values).equals(mode.equals("unrelated") ? "nodata" : mode),
                    "wrong result for " + mode);
        }
    }

    // Only loopback traffic. The client must use the DNS hostname for SNI
    // and certificate validation even when connecting to the configured IP.
    private static String[] local(SSLContext context, String host, String mode) throws Exception {
        try (SSLServerSocket server = (SSLServerSocket) context.getServerSocketFactory()
                .createServerSocket(0, 1, InetAddress.getByName("127.0.0.1"))) {
            server.setSoTimeout(5000);
            Throwable[] error = new Throwable[1];
            Thread peer = new Thread(() -> {
                try (SSLSocket socket = (SSLSocket) server.accept()) {
                    socket.setSoTimeout(5000);
                    socket.startHandshake();
                    ExtendedSSLSession session = (ExtendedSSLSession) socket.getSession();
                    if (!session.getRequestedServerNames().contains(new SNIHostName(host)))
                        throw new AssertionError("SNI missing");
                    byte[][] q = questions(socket.getInputStream());
                    OutputStream out = socket.getOutputStream();
                    if (mode.equals("silent")) return;
                    if (mode.equals("timeout")) {
                        // Wait for the client to time out and close the TLS session.
                        socket.getInputStream().read();
                        return;
                    }
                    if (mode.equals("short")) {
                        out.write(new byte[]{0, 60, 1, 2});
                        out.flush();
                        return;
                    }
                    send(out, q[2], "alias");
                    send(out, q[0], mode);
                    send(out, q[1], "ok");
                } catch (Throwable t) {
                    if (!(mode.equals("badHost") && t instanceof IOException)) error[0] = t;
                }
            });
            peer.setDaemon(true);
            peer.start();
            String[] values = DotProbe.probe(context.getSocketFactory(), "127.0.0.1",
                    host, server.getLocalPort(), mode.equals("timeout") ? 1500 : 5000);
            peer.join(6000);
            check(!peer.isAlive(), "test peer hung");
            if (error[0] != null) throw new AssertionError(error[0]);
            return values;
        }
    }

    public static void main(String[] args) throws Exception {
        codecTests();
        KeyStore store = KeyStore.getInstance("PKCS12");
        char[] password = "test-only".toCharArray();
        try (InputStream input = new FileInputStream(args[0])) { store.load(input, password); }
        KeyManagerFactory keys = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm());
        keys.init(store, password);
        TrustManagerFactory trust = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm());
        trust.init(store);
        SSLContext context = SSLContext.getInstance("TLS");
        context.init(keys.getKeyManagers(), trust.getTrustManagers(), null);
        String[] valid = local(context, "resolver.test", "ok");
        check(Arrays.equals(valid, new String[]{"192.0.2.1", "192.0.2.1", "192.0.2.2"}),
                "out-of-order responses or compressed CNAME lost");
        check(DotProbe.summary(valid).equals("answered"), "positive DoT result");
        String[] partial = local(context, "resolver.test", "nxdomain");
        check(DotProbe.summary(partial).equals("partial") && partial[0].equals("nxdomain"),
                "negative reply must remain distinct");
        for (String mode : new String[]{"silent", "short"})
            check(DotProbe.summary(local(context, "resolver.test", mode)).equals("no_reply"),
                    "handshake alone or incomplete frame was accepted");
        check(DotProbe.summary(local(context, "resolver.test", "timeout")).equals("timeout"),
                "the server accepted the queries but never sent a reply");
        check(DotProbe.summary(local(context, "wrong.test", "badHost")).equals("cert"),
                "certificate hostname mismatch was accepted");
        System.out.println("PASS " + checks + " DoT checks including loopback TLS");
    }
}
