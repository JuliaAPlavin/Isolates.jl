// The failure frame of a connection (Isolates' wire format): message kind 0, then the failure's text as a String (Int64
// count of UTF-8 bytes, the bytes). The page's and the Web Workers' JS parts make them for failures outside Julia.
const utf8 = new TextEncoder();

export function failureFrame(text) {
  const t = utf8.encode(text);
  const b = new Uint8Array(12 + t.length);
  const v = new DataView(b.buffer);
  v.setInt32(0, 0, true);
  v.setBigInt64(4, BigInt(t.length), true);
  b.set(t, 12);
  return b;
}
