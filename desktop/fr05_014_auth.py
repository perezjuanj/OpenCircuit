#!/usr/bin/env python3
"""RingConn Gen3 FR05.014 per-connect BLE auth — reversed recipe (🟢 confirmed on hardware).

The ring challenges with:   81 00 <rand4(4)> 01 <xor>      (xor = XOR of the first 7 bytes)
The client must answer with: 01 01 <reply3(3)> <xor>

  reply3 = blake2s_256( bytes(b ^ mac6[-1] for b in rand4) + mac6 )[29:32]

Inputs are ONLY the ring's own challenge (rand4) and its public 6-byte BLE MAC.
There is NO per-device secret and NO cloud dependency — any Gen3 ring can be
authenticated offline from its MAC alone.

The XOR key is the last MAC byte (mac6[5]); confirmed MAC-derived (no baked
constant in the per-connect path). For the tested ring mac6[5]==0xAE. MAC[4] vs
[5] is indistinguishable on that ring (ends AE:AE); mac6.last is the principled
reading. No per-device secret -> offline from the public MAC alone.
"""
import hashlib


def auth_reply(rand4: bytes, mac6: bytes) -> bytes:
    """3-byte reply payload for a 4-byte ring challenge and the ring's 6-byte MAC."""
    assert len(rand4) == 4 and len(mac6) == 6
    pre = bytes(b ^ mac6[5] for b in rand4) + mac6
    return hashlib.blake2s(pre, digest_size=32).digest()[29:32]

def frame_xor(payload: bytes) -> int:
    x = 0
    for b in payload:
        x ^= b
    return x

def reply_frame(rand4: bytes, mac6: bytes) -> bytes:
    p3 = auth_reply(rand4, mac6)
    body = bytes([0x01, 0x01]) + p3
    return body + bytes([frame_xor(body)])

if __name__ == "__main__":
    import sys
    # self-check on the synthetic vector from docs/PROTOCOL.md §5.8.1 (no real device data)
    assert auth_reply(bytes.fromhex("01020304"), bytes.fromhex("aabbccddeeff")).hex() == "6ba79f"
    assert reply_frame(bytes.fromhex("01020304"), bytes.fromhex("aabbccddeeff")).hex() == "01016ba79f53"
    if len(sys.argv) > 2:
        mac = bytes.fromhex(sys.argv[1].replace(":", ""))
        print("reply3 =", auth_reply(bytes.fromhex(sys.argv[2]), mac).hex())
    else:
        print("self-check OK. usage: fr05_014_auth.py <MAC hex/colons> <rand4 hex>")
