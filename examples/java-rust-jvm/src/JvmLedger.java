package ffi;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.security.MessageDigest;

public final class JvmLedger {
    private JvmLedger() {}

    public static String jvmRuntimeInfo() {
        boolean virtual = false;
        try {
            Object v = Thread.class.getMethod("isVirtual").invoke(Thread.currentThread());
            if (v instanceof Boolean b) {
                virtual = b;
            }
        } catch (Throwable ignored) {
            virtual = false;
        }
        return "Java " + Runtime.version().feature()
            + " (" + (virtual ? "virtual-thread" : "platform-thread") + ")";
    }

    public static String sha256Hex(Object dataObj) {
        byte[] data = (dataObj instanceof byte[] arr) ? arr : new byte[0];
        try {
            byte[] digest = MessageDigest.getInstance("SHA-256").digest(data);
            char[] hex = "0123456789abcdef".toCharArray();
            char[] out = new char[digest.length * 2];
            for (int i = 0; i < digest.length; i++) {
                int v = digest[i] & 0xFF;
                out[i * 2] = hex[v >>> 4];
                out[i * 2 + 1] = hex[v & 0x0F];
            }
            return new String(out);
        } catch (Exception e) {
            throw new RuntimeException(e);
        }
    }

    public static int netAmountCents(int grossCents, double taxRatePct) {
        BigDecimal gross = BigDecimal.valueOf(grossCents);
        BigDecimal factor = BigDecimal.ONE.add(
            BigDecimal.valueOf(taxRatePct).divide(BigDecimal.valueOf(100), 6, RoundingMode.HALF_EVEN)
        );
        return gross.multiply(factor).setScale(0, RoundingMode.HALF_EVEN).intValueExact();
    }
}
