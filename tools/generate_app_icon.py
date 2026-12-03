"""生成蓝色门禁与蓝牙标识图标；需要 Pillow，可重复生成全部 iPhone 图标尺寸。"""
from pathlib import Path
import json

from PIL import Image, ImageDraw


ROOT = Path(__file__).resolve().parents[1]
ASSETS = ROOT / "ios/BluOpen/Assets.xcassets"
OUTPUT = ASSETS / "AppIcon.appiconset"


def make_icon():
    """以高分辨率绘制不透明图标，由系统裁切桌面圆角。"""
    scale = 3
    image = Image.new("RGB", (1024, 1024))
    pixels = image.load()
    for y in range(1024):
        for x in range(1024):
            blend = (x + y) / 2046
            pixels[x, y] = tuple(round(a + (b - a) * blend)
                                 for a, b in zip((30, 139, 246), (18, 65, 183)))
    image = image.resize((1024 * scale, 1024 * scale))
    draw = ImageDraw.Draw(image)

    def line(points, width, color="white"):
        coords = [(x * scale, y * scale) for x, y in points]
        draw.line(coords, fill=color, width=width * scale, joint="curve")
        radius = width * scale / 2
        for x, y in coords:
            draw.ellipse((x - radius, y - radius, x + radius, y + radius), fill=color)

    # 门框与向外打开的门扇，保留清晰的门把手。
    line([(236, 772), (236, 252), (560, 252), (560, 772)], 44)
    draw.polygon([(x * scale, y * scale) for x, y in
                  [(254, 274), (466, 340), (466, 810), (254, 748)]], fill="white")
    draw.ellipse((409 * scale, 548 * scale, 437 * scale, 576 * scale), fill=(24, 100, 213))
    # 标准蓝牙轮廓，与门扇并列，缩小后仍可辨认。
    line([(652, 404), (812, 564), (732, 644), (732, 324),
          (812, 404), (652, 564)], 34)
    return image.resize((1024, 1024), Image.Resampling.LANCZOS)


def main():
    """输出资源目录及完整的 iPhone 与 App Store 图标。"""
    OUTPUT.mkdir(parents=True, exist_ok=True)
    icon = make_icon()
    images = []
    for size in (20, 29, 40, 60):
        for scale in (2, 3):
            pixels = size * scale
            filename = f"AppIcon-{pixels}.png"
            icon.resize((pixels, pixels), Image.Resampling.LANCZOS).save(OUTPUT / filename)
            images.append({"filename": filename, "idiom": "iphone",
                           "size": f"{size}x{size}", "scale": f"{scale}x"})
    icon.save(OUTPUT / "AppIcon-1024.png")
    images.append({"filename": "AppIcon-1024.png", "idiom": "ios-marketing",
                   "size": "1024x1024", "scale": "1x"})
    metadata = {"version": 1, "author": "xcode"}
    (ASSETS / "Contents.json").write_text(json.dumps({"info": metadata}, indent=2) + "\n", encoding="utf-8")
    (OUTPUT / "Contents.json").write_text(json.dumps({"images": images, "info": metadata}, indent=2) + "\n", encoding="utf-8")
    print("Generated AppIcon assets")


if __name__ == "__main__":
    main()
