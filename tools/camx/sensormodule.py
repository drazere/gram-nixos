#!/usr/bin/env python3
"""Pull register-write blocks out of a CamX com.qti.sensormodule.*.bin
(Chromatix "Parameter Parser V1.4.0" serialization).

Layout found by inspection (64-bit little-endian words):
  record  = id, regAddr, 1, id+1, addrType, dataType, operation, 1, id+2, delayUs
            (ids increase by 3 from record to record)
  values  = after the last record: (regData, ?) word pairs, one per record,
            starting at the last record's final word.
"""
import struct, sys, json

def blocks(path):
    d = open(path, 'rb').read()
    W = struct.unpack_from('<%dQ' % (len(d) // 8), d, 0)
    n, i, out = len(W), 0, []
    while i < n - 10:
        a = W[i:i + 10]
        if a[2] == 1 and a[3] == a[0] + 1 and a[8] == a[0] + 2 and a[7] == 1 \
           and a[1] < 0x10000 and a[4] in (1, 2, 4) and a[5] in (1, 2, 4):
            j, recs = i, []
            while j < n - 10:
                b = W[j:j + 10]
                if not (b[3] == b[0] + 1 and b[8] == b[0] + 2 and b[2] == 1):
                    break
                if recs and b[0] != recs[-1]['id'] + 3:
                    break
                recs.append(dict(id=b[0], addr=b[1], at=b[4], dt=b[5], op=b[6], delay=b[9]))
                j += 10
            v = j - 1  # values start at the last record's final word
            for k, r in enumerate(recs):
                r['data'] = W[v + 2 * k]
                r['delay'] = 0 if k == len(recs) - 1 else r['delay']
            out.append(dict(word=i, regs=[(r['addr'], r['data'], r['dt'], r['delay']) for r in recs]))
            i = v + 2 * len(recs)
        else:
            i += 1
    return out

if __name__ == '__main__':
    bl = blocks(sys.argv[1])
    if len(sys.argv) > 2:
        b = bl[int(sys.argv[2])]
        for a, v, dt, dl in b['regs']:
            print('{0x%04x, 0x%0*x},%s' % (a, 2 * dt, v, ' /* delay %d us */' % dl if dl else ''))
    else:
        for k, b in enumerate(bl):
            r = dict((a, v) for a, v, _, _ in b['regs'])
            sz = ''
            for wa, ha in ((0x34c, 0x34e), (0x3808, 0x380a)):
                if wa in r and ha in r:
                    w = r[wa] if r[wa] > 0xff else (r[wa] << 8) | r.get(wa + 1, 0)
                    h = r[ha] if r[ha] > 0xff else (r[ha] << 8) | r.get(ha + 1, 0)
                    sz = '%dx%d' % (w, h)
            print('%3d @%7d  %4d regs  %s' % (k, b['word'], len(b['regs']), sz))
