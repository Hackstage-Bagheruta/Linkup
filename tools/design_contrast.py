#!/usr/bin/env python3
"""WCAG 2.x contrast ratios for docs/design/tokens.md §5 (alpha colours composited first)."""
def lin(c):
    c/=255
    return c/12.92 if c<=0.03928 else ((c+0.055)/1.055)**2.4
def L(rgb): r,g,b=[lin(x) for x in rgb]; return 0.2126*r+0.7152*g+0.0722*b
def blend(fg,a,bg): return tuple(a*f+(1-a)*b for f,b in zip(fg,bg))
def cr(a,b):
    la,lb=L(a),L(b); hi,lo=max(la,lb),min(la,lb); return (hi+0.05)/(lo+0.05)
W=(255,255,255);K=(0,0,0);G=(0,255,0);C=(255,106,96);V=(0xE2,0x4C,0xF8)
Y=(0xFF,0xE1,0x4D);O=(0xFF,0x9F,0x1C);R=(0xFF,0x3B,0x30)
S0=(0x0C,0x0D,0x0C);S1=(0x16,0x18,0x16);S2=(0x19,0x1B,0x19)
glass=blend(W,0.05,K)
glassS1=blend(W,0.05,S1)
pairs=[
("white","#000",W,K),("white","#161816",W,S1),("white","glass on #000",W,glass),
("white@66%","#000",blend(W,.66,K),K),("white@66%","#161816",blend(W,.66,S1),S1),("white@66%","glass on #000",blend(W,.66,glass),glass),
("white@46%","#000",blend(W,.46,K),K),("white@46%","#161816",blend(W,.46,S1),S1),("white@46%","glass on #000",blend(W,.46,glass),glass),
("#00FF00","#000",G,K),("#00FF00","#161816",G,S1),("#00FF00","glass on #000",G,glass),
("black","#00FF00",K,G),
("#FF6A60","#000",C,K),("#FF6A60","#161816",C,S1),("#FF6A60","glass on #000",C,glass),
("black","#FF6A60",K,C),("white","#FF6A60",W,C),("white","#00FF00",W,G),
("#00FF00 @16% chip bg","green text",G,blend(G,.16,K)),
# REDESIGN-2 violet pairs (tokens.md §1b)
("#E24CF8","#000",V,K),("#E24CF8","#161816",V,S1),("#E24CF8","glass on #000",V,glass),
("black","#E24CF8",K,V),("white","#E24CF8",W,V),
("white","surface2 own bubble",W,S2),
("#E24CF8","featured card (7% #DF0BF6 over #161816)",V,blend((0xDF,0x0B,0xF6),.07,S1)),
("white","featured card (7% #DF0BF6 over #161816)",W,blend((0xDF,0x0B,0xF6),.07,S1)),
("#E24CF8","violetSoft chip",V,blend(V,.16,K)),
("#E24CF8","violetSoft on #161816",V,blend(V,.16,S1)),
("#FF6A60","alertSoft chip",C,blend(C,.16,K)),
# CROWD-COLORS data scale (tokens.md §1c): level word on surface1, queue chip text on 16% of itself
("#FFE14D crowd2","#161816",Y,S1),("#FF9F1C crowd3","#161816",O,S1),("#FF3B30 crowd4","#161816",R,S1),
("#FFE14D crowd2","16% chip",Y,blend(Y,.16,K)),("#FF9F1C crowd3","16% chip",O,blend(O,.16,K)),("#FF3B30 crowd4","16% chip",R,blend(R,.16,K)),
]
for n,b,f,bg in pairs: print(f"{n:22s} on {b:16s} {cr(f,bg):5.2f}")
print("glass hex", ['%02X'%round(x) for x in glass])
