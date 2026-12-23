"""Qué traen las fuentes del sistema que usa el motor: caras, estilo, tablas y cmap (solo nombres y códigos)."""
import glob

from fontTools.ttLib import TTCollection, TTFont

D = '/System/Library/Fonts/'
for p in ('Times.ttc', 'Helvetica.ttc', 'Courier.ttc', 'ZapfDingbats.ttf', 'Symbol.ttf', 'Supplemental/Arial Narrow*.ttf',
          'Supplemental/Symbol.ttf', 'Supplemental/ZapfDingbats.ttf', 'Supplemental/Times New Roman.ttf',
          'Supplemental/Wingdings.ttf'):
    for f in sorted(glob.glob(D + p)):
        caras = TTCollection(f).fonts if f.endswith('.ttc') else [TTFont(f)]
        for i, t in enumerate(caras):
            print(f, i, t['name'].getDebugName(4), 'macStyle', t['head'].macStyle, 'upm', t['head'].unitsPerEm,
                  'tablas', ' '.join(t.keys()))
            for s in t['cmap'].tables:
                k = sorted(s.cmap)
                print('   cmap', s.platformID, s.platEncID, s.format, len(k), [hex(x) for x in k[:3] + k[-2:]])
            if 'Dingbats' in f:
                print('   ', {hex(k): v for k, v in t.getBestCmap().items()})
