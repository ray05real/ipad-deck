"""Makes a small picture that iOS takes for a screenshot: red above blue, with the note that iOS puts in its own."""
import struct, sys, zlib

def chunk(kind, data): return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

width, height = 60, 90
rows = b"".join(b"\0" + (b"\xff\0\0" if y < height // 2 else b"\0\0\xff") * width for y in range(height))
note = b"ASCII\0\0\0Screenshot"
exif = (b"MM\0*" + struct.pack(">IH", 8, 1) + struct.pack(">HHII", 0x8769, 4, 1, 26) + struct.pack(">I", 0)
        + struct.pack(">H", 1) + struct.pack(">HHII", 0x9286, 7, len(note), 44) + struct.pack(">I", 0) + note)
with open(sys.argv[1], "wb") as f:
    f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)) + chunk(b"eXIf", exif)
            + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))
