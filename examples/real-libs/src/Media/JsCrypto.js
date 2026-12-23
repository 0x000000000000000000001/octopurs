import crypto from "node:crypto";
import zlib from "node:zlib";

// Persistent Ed25519 keypair generated once per JS worker using Node's native OpenSSL crypto.
const { publicKey, privateKey } = crypto.generateKeyPairSync("ed25519");

export const jsBrotliEd25519Impl = (rawHex) => () => {
  const raw = Buffer.from(rawHex, "hex");
  const compressed = zlib.brotliCompressSync(raw);
  const sig = crypto.sign(null, compressed, privateKey);
  const verified = crypto.verify(null, compressed, publicKey, sig);
  return {
    compressedHex: compressed.toString("hex"),
    sigHex: sig.toString("hex"),
    verified,
  };
};
