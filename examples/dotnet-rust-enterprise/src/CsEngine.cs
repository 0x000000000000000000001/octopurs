using System;
using System.Security.Cryptography;

namespace CsEngine;

public static class FFI
{
    public static string DotnetRuntimeInfo() =>
        ".NET " + Environment.Version.Major + "." + Environment.Version.Minor;

    public static string Sha256Hex(byte[] data)
    {
        byte[] hash = SHA256.HashData(data ?? Array.Empty<byte>());
        return Convert.ToHexString(hash).ToLowerInvariant();
    }

    public static int ApplyTaxCents(int netCents, int taxBps)
    {
        decimal total = netCents * (1m + (taxBps / 10000m));
        return (int)Math.Round(total, 0, MidpointRounding.ToEven);
    }
}
