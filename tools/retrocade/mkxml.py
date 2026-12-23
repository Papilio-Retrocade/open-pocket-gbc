"""gb.xml -> gzip -n -> one hex byte per line for $readmemh (what `gzip -n x.xml; xxd -c1 -p x.xml.gz` gives).
Usage: python -I tools/retrocade/mkxml.py rtl/retrocade/gb.xml rtl/retrocade/gb_xml.hex"""
import gzip, io, sys
src, dst = sys.argv[1:3]
raw = open(src, 'rb').read()
buf = io.BytesIO()
with gzip.GzipFile(filename='', mode='wb', fileobj=buf, compresslevel=9, mtime=0) as g:
    g.write(raw)
z = buf.getvalue()
open(dst, 'w', newline='\n').write(''.join('%02x\n' % b for b in z))
print('%s: %d bytes xml -> %d bytes gzip -> %s' % (src, len(raw), len(z), dst))
