import sys
from PIL import Image, ImageDraw
out, cols, height, files = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4:]
ims = []
for f in files:
    i = Image.open(f).convert("RGB"); i = i.resize((max(1, i.width * height // i.height), height)); ims.append((f.split("/")[-1], i))
w = max(i.width for _, i in ims) + 10; rows = -(-len(ims) // cols)
s = Image.new("RGB", (w * cols, rows * (height + 24)), "white"); d = ImageDraw.Draw(s)
for n, (name, i) in enumerate(ims):
    x, y = n % cols * w, n // cols * (height + 24); d.text((x + 4, y + 6), name, fill="black"); s.paste(i, (x, y + 22))
s.save(out)
