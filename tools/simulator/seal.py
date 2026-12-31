"""The comma's encryption (SPAE v1) in plain Python, so that the simulator tools need nothing installed. Same bytes as the plugin's seal_spad.py.

Plain Python takes no care to hide its keys from other programs on this computer. That is fine for the throwaway key here and for nothing else.
"""
import hashlib
import hmac
import os
import struct

# Anyone may know this key. It opens nothing but the simulator link. The app has the same one in ADASLink.swift.
LINK_KEY = b"starpilot simulator link, no key"
WRAP_INFO = b"starpilot-spad-v1/wrap"
PLAIN_LEN = 150


def _tables():
  box, inverse, p, q = [0] * 256, None, 1, 1
  while True:
    p ^= (p << 1) & 255 ^ (27 if p & 128 else 0)
    for shift in (1, 2, 4):
      q ^= q << shift & 255
    if q & 128:
      q ^= 9
    box[p] = q ^ (q << 1 | q >> 7) & 255 ^ (q << 2 | q >> 6) & 255 ^ (q << 3 | q >> 5) & 255 ^ (q << 4 | q >> 4) & 255 ^ 99
    if p == 1:
      break
  box[0] = 99
  double = lambda a: a << 1 & 255 ^ (27 if a & 128 else 0)
  first = [double(s) << 24 | s << 16 | s << 8 | double(s) ^ s for s in box]
  return box, [[(word >> 8 * k | word << 32 - 8 * k) & 0xffffffff for word in first] for k in range(4)]


BOX, MIX = _tables()


class AES256:
  def __init__(self, key):
    words, factor = list(struct.unpack(">8I", key)), 1
    sub = lambda w: BOX[w >> 24] << 24 | BOX[w >> 16 & 255] << 16 | BOX[w >> 8 & 255] << 8 | BOX[w & 255]
    for i in range(8, 60):
      word = words[-1]
      if i % 8 == 0:
        word = sub((word << 8 | word >> 24) & 0xffffffff) ^ factor << 24
        factor <<= 1
      elif i % 8 == 4:
        word = sub(word)
      words.append(words[i - 8] ^ word)
    self.words = words

  def block(self, data):
    w, (a, b, c, d) = self.words, struct.unpack(">4I", data)
    a, b, c, d = a ^ w[0], b ^ w[1], c ^ w[2], d ^ w[3]
    m0, m1, m2, m3 = MIX
    for i in range(4, 56, 4):
      a, b, c, d = (m0[a >> 24] ^ m1[b >> 16 & 255] ^ m2[c >> 8 & 255] ^ m3[d & 255] ^ w[i],
                    m0[b >> 24] ^ m1[c >> 16 & 255] ^ m2[d >> 8 & 255] ^ m3[a & 255] ^ w[i + 1],
                    m0[c >> 24] ^ m1[d >> 16 & 255] ^ m2[a >> 8 & 255] ^ m3[b & 255] ^ w[i + 2],
                    m0[d >> 24] ^ m1[a >> 16 & 255] ^ m2[b >> 8 & 255] ^ m3[c & 255] ^ w[i + 3])
    last = lambda p, q, r, s, k: (BOX[p >> 24] << 24 | BOX[q >> 16 & 255] << 16 | BOX[r >> 8 & 255] << 8 | BOX[s & 255]) ^ k
    return struct.pack(">4I", last(a, b, c, d, w[56]), last(b, c, d, a, w[57]), last(c, d, a, b, w[58]), last(d, a, b, c, w[59]))


def _times(x, y):
  out = 0
  for bit in range(127, -1, -1):
    if y >> bit & 1:
      out ^= x
    x = x >> 1 ^ (0xe1 << 120 if x & 1 else 0)
  return out


def gcm(key, nonce, extra, plain):
  """AES-256-GCM with a 12-byte nonce: the encrypted bytes and the 16-byte tag."""
  aes = AES256(key)
  h = int.from_bytes(aes.block(bytes(16)), "big")
  stream = b"".join(aes.block(nonce + struct.pack(">I", i + 2)) for i in range((len(plain) + 15) // 16))
  sealed = bytes(a ^ b for a, b in zip(plain, stream))
  mac = 0
  for part in (extra, sealed, struct.pack(">QQ", len(extra) * 8, len(sealed) * 8)):
    for at in range(0, len(part), 16):
      mac = _times(mac ^ int.from_bytes(part[at:at + 16].ljust(16, b"\0"), "big"), h)
  return sealed + (mac ^ int.from_bytes(aes.block(nonce + b"\0\0\0\1"), "big")).to_bytes(16, "big")


def wrap_key(pairing_key, session_id):
  secret = hmac.new(session_id, pairing_key, hashlib.sha256).digest()
  return hmac.new(secret, WRAP_INFO + b"\x01", hashlib.sha256).digest()


class Session:
  """One run of the comma's plugin: a fresh stream key, the packet that hands it over, and a counter that only goes up."""

  def __init__(self, pairing_key=LINK_KEY, session_id=None, stream_key=None, counter=0):
    self.id, self.key, self.counter = session_id or os.urandom(16), stream_key or os.urandom(32), counter
    head = struct.pack("<4sBB16s", b"SPAE", 1, 2, self.id)
    self.key_packet = head + gcm(wrap_key(pairing_key, self.id), bytes(12), head, self.key)

  def seal(self, spad):
    if len(spad) > PLAIN_LEN:
      raise ValueError("Packet too long")
    counter, self.counter = self.counter, self.counter + 1
    head = struct.pack("<4sBB4sI", b"SPAE", 1, 1, self.id[:4], counter)
    return head + gcm(self.key, self.id[:4] + struct.pack("<Q", counter), head, spad.ljust(PLAIN_LEN, b"\0"))
