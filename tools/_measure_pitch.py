"""从终端截图里量行距（行高）与字符间距，用来和原版逐像素比对。"""
import sys

from PIL import Image


def ink_rows(path, x0, x1, y0, y1, bg_tol=40):
    im = Image.open(path).convert("RGB")
    px = im.load()
    rows = []
    for y in range(y0, y1):
        ink = 0
        for x in range(x0, x1, 2):
            r, g, b = px[x, y]
            # 与主题背景 (37,78,89) 的差
            if abs(r - 37) + abs(g - 78) + abs(b - 89) > bg_tol:
                ink += 1
        rows.append(ink)
    return rows


def pitch_of(rows, min_ink=3):
    """返回 (行带起点列表, 相邻起点差的中位数)。"""
    bands = []
    inside = False
    for i, ink in enumerate(rows):
        if ink >= min_ink and not inside:
            bands.append(i)
            inside = True
        elif ink < min_ink:
            inside = False
    diffs = [b - a for a, b in zip(bands, bands[1:]) if 10 < b - a < 200]
    diffs.sort()
    med = diffs[len(diffs) // 2] if diffs else 0
    return bands, med


def main():
    path = sys.argv[1]
    x0, x1, y0, y1 = (int(v) for v in sys.argv[2:6])
    rows = ink_rows(path, x0, x1, y0, y1)
    bands, med = pitch_of(rows)
    print("行带起点(前12):", bands[:12])
    print("行带数:", len(bands), "行距中位数:", med)
    if len(bands) >= 2:
        print("相邻间距:", [b - a for a, b in zip(bands, bands[1:])][:10])


if __name__ == "__main__":
    main()
