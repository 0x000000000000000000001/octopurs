export const mkArrayBuffer = (s) => {
  const u8 = new TextEncoder().encode(s);
  return u8.buffer.slice(u8.byteOffset, u8.byteOffset + u8.byteLength);
};

export const arrayBufferByteLen = (ab) => ab.byteLength;
