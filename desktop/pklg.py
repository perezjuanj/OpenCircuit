# Parse an iOS PacketLogger .pklg (from sysdiagnose) -> ATT frames to/from the ring. Usage: python3 pklg.py file.pklg
import sys, struct
data=open(sys.argv[1],'rb').read()
P=sys.argv[1]
i=0; out=[]
# PacketLogger: [len(4 BE)][ts_s(4)][ts_us(4)][type(1)][payload...]
while i+4<=len(data):
    ln=struct.unpack('>I',data[i:i+4])[0]
    if ln<9 or i+4+ln>len(data): break
    rec=data[i+4:i+4+ln]; i+=4+ln
    typ=rec[8]; pl=rec[9:]
    if typ not in (0x02,0x03): continue            # ACL sent/recv
    if len(pl)<8: continue
    dlen=struct.unpack('<H',pl[2:4])[0]
    l2len,cid=struct.unpack('<HH',pl[4:8])
    if cid!=0x0004: continue                        # ATT channel
    att=pl[8:8+l2len]
    if not att: continue
    op=att[0]
    if op in (0x52,0x12,0x1b,0x1d,0x1e,0x18,0x13) and len(att)>=3:
        h=struct.unpack('<H',att[1:3])[0]; val=att[3:]
    else:
        h=None; val=att
    d='TX' if typ==0x02 else 'RX'
    out.append((d,op,h,val.hex()))
# print frames touching ring handles or looking like FR05.014
RING={0x0802,0x0804}
for d,op,h,v in out:
    tag=''
    if h in RING: tag='*RING*'
    if v[:4] in ('0100','8100','0101') or v[:2] in ('05',): tag+='!'
    if tag:
        print(f"{d} op=0x{op:02x} h={('0x%04x'%h) if h else '-':>6} {tag:8} {v}")
print(f"\n[{len(out)} ATT PDUs total]")
