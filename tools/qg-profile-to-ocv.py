#!/usr/bin/env python3
"""Convert a Qualcomm QG battery profile (downstream batterydata-*.dtsi) into
mainline simple-battery `ocv-capacity-table-0` (25 C) + an average internal
resistance, so the fuel gauge can map OCV -> state of charge.
Usage: qg-profile-to-ocv.py batterydata-J6B-nvt-5020mah.dtsi [temp_c]"""
import re, sys

def lut(text, name):
    m = re.search(r'qcom,%s\s*\{(.*?)\};' % re.escape(name), text, re.S)
    body = m.group(1)
    def nums(key):
        mm = re.search(key + r'\s*=\s*(.*?);', body, re.S)
        return [int(x) for x in re.findall(r'\(?-?\d+\)?', mm.group(1).replace('(', '').replace(')', ''))]
    cols = nums('qcom,lut-col-legend'); rows = nums('qcom,lut-row-legend'); data = nums('qcom,lut-data')
    assert len(data) == len(rows) * len(cols), (name, len(data), len(rows), len(cols))
    return cols, rows, [data[i*len(cols):(i+1)*len(cols)] for i in range(len(rows))]

text = open(sys.argv[1]).read()
temp = int(sys.argv[2]) if len(sys.argv) > 2 else 25
cols, rows, v = lut(text, 'pc-temp-v1-lut')
c = cols.index(temp)
# rows: percent * 100 (10000 = 100.00 %); data: voltage in 0.1 mV
points = {}
for pc, row in zip(rows, v):
    pct = round(pc / 100)
    if pct not in points:                 # keep the first (highest-voltage) sample per integer %
        points[pct] = row[c] * 100        # -> uV
pts = sorted(points.items(), reverse=True)
zc, zr, z = lut(text, 'pc-temp-z1-lut')
zcol = zc.index(temp)
# z data looks like 0.01 mOhm units (11325 -> 113.25 mOhm); use mean over 20..90 %
mid = [row[zcol] for pc, row in zip(zr, z) if 2000 <= pc <= 9000]
r_uohm = round(sum(mid) / len(mid) * 10)
print(f"/* from {sys.argv[1].split('/')[-1]}, pc-temp-v1-lut @ {temp} C, {len(pts)} points */")
print(f"ocv-capacity-celsius = <{temp}>;")
print("ocv-capacity-table-0 = " + ",\n\t".join(f"<{uv} {pct}>" for pct, uv in pts) + ";")
print(f"factory-internal-resistance-micro-ohms = <{r_uohm}>;")
