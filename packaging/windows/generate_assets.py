#!/usr/bin/env python3
from pathlib import Path
import struct
import io
from PIL import Image, ImageDraw

BG_PREVIEW = (0x13, 0x14, 0x1A)
BG_WINDOW = (0x1D, 0x1F, 0x26)
BG_BASE = (0x27, 0x2A, 0x33)
BG_CONTROL = (0x3C, 0x40, 0x4D)
TEXT = (0xFF, 0xFF, 0xFF)
PRIMARY = (0x28, 0x4C, 0xB8)
PRIMARY_HOVER = (0x47, 0x6B, 0xD7)


def blend(foreground, background, alpha):
    return tuple(
        int(round(foreground[channel] * alpha + background[channel] * (1.0 - alpha)))
        for channel in range(3)
    )


def rgba(color, alpha=255):
    return (color[0], color[1], color[2], alpha)


def draw_cut_rect(draw, box, radius, fill, outline=None, width=1):
    if radius <= 0:
        draw.rectangle(box, fill=fill, outline=outline, width=width)
        return
    draw.rounded_rectangle(box, radius=radius, fill=fill, outline=outline, width=width)


def render_mark(size):
    scale = 4 if size >= 32 else 8
    canvas_size = size * scale
    image = Image.new("RGBA", (canvas_size, canvas_size), (0, 0, 0, 0))
    draw = ImageDraw.Draw(image)

    margin = max(scale, int(round(canvas_size * 0.04)))
    outer_box = (margin, margin, canvas_size - margin - 1, canvas_size - margin - 1)
    outer_radius = max(scale, int(round(canvas_size * 0.025))) if size >= 24 else 0
    rim_width = max(scale, int(round(canvas_size * 0.014)))
    rim_color = rgba(blend(TEXT, BG_WINDOW, 0.28))

    draw_cut_rect(draw, outer_box, outer_radius, rgba(BG_WINDOW), rim_color, rim_width)

    slab_inset = int(round(canvas_size * 0.10))
    slab_box = (slab_inset, slab_inset, canvas_size - slab_inset - 1, canvas_size - slab_inset - 1)
    slab_radius = max(scale // 2, int(round(canvas_size * 0.015))) if size >= 32 else 0
    slab_border = rgba(blend(TEXT, BG_BASE, 0.16))
    draw_cut_rect(draw, slab_box, slab_radius, rgba(BG_BASE), slab_border, max(1, scale))

    frame_inset = int(round(canvas_size * 0.21))
    frame_end = canvas_size - frame_inset - 1
    arm = int(round(canvas_size * 0.20))
    stroke = max(scale * 2 if size <= 24 else scale, int(round(canvas_size * 0.070)))

    brackets = [
        (frame_inset, frame_inset, frame_inset + arm, frame_inset + stroke),
        (frame_inset, frame_inset, frame_inset + stroke, frame_inset + arm),
        (frame_end - arm, frame_inset, frame_end, frame_inset + stroke),
        (frame_end - stroke, frame_inset, frame_end, frame_inset + arm),
        (frame_inset, frame_end - stroke, frame_inset + arm, frame_end),
        (frame_inset, frame_end - arm, frame_inset + stroke, frame_end),
        (frame_end - arm, frame_end - stroke, frame_end, frame_end),
        (frame_end - stroke, frame_end - arm, frame_end, frame_end),
    ]
    for rect in brackets:
        draw.rectangle(rect, fill=rgba(TEXT))

    well_inset = int(round(canvas_size * 0.34))
    well_box = (well_inset, well_inset, canvas_size - well_inset - 1, canvas_size - well_inset - 1)
    well_radius = max(scale // 2, int(round(canvas_size * 0.012))) if size >= 32 else 0
    draw_cut_rect(draw, well_box, well_radius, rgba(BG_PREVIEW), rgba(blend(TEXT, BG_PREVIEW, 0.20)), max(1, scale // 2))

    dot_radius = int(round(canvas_size * 0.115))
    center = canvas_size / 2.0
    dot_box = (
        int(round(center - dot_radius)),
        int(round(center - dot_radius)),
        int(round(center + dot_radius)),
        int(round(center + dot_radius)),
    )
    draw.ellipse(dot_box, fill=rgba(PRIMARY))

    core_radius = int(round(canvas_size * 0.072))
    core_box = (
        int(round(center - core_radius)),
        int(round(center - core_radius)),
        int(round(center + core_radius)),
        int(round(center + core_radius)),
    )
    draw.ellipse(core_box, fill=rgba(PRIMARY_HOVER))

    return image.resize((size, size), Image.Resampling.LANCZOS)


def encode_dib_entry(icon_image):
    width, height = icon_image.size
    pixels = icon_image.convert("RGBA")
    raw_pixels = pixels.tobytes()

    xor_rows = bytearray()
    and_rows = bytearray()
    and_stride = ((width + 31) // 32) * 4

    for y in range(height - 1, -1, -1):
        and_row = bytearray(and_stride)
        for x in range(width):
            offset = (y * width + x) * 4
            red = raw_pixels[offset]
            green = raw_pixels[offset + 1]
            blue = raw_pixels[offset + 2]
            alpha = raw_pixels[offset + 3]
            xor_rows.extend((blue, green, red, alpha))
            if alpha < 128:
                and_row[x // 8] |= 1 << (7 - (x % 8))
        and_rows.extend(and_row)

    bitmap_info_header = struct.pack(
        "<IiiHHIIiiII",
        40,
        width,
        height * 2,
        1,
        32,
        0,
        len(xor_rows) + len(and_rows),
        0,
        0,
        0,
        0,
    )
    return bitmap_info_header + xor_rows + and_rows


def write_ico(path, sizes):
    entries = []
    for size in sizes:
        icon_image = render_mark(size)
        if size >= 256:
            buffer = io.BytesIO()
            icon_image.save(buffer, format="PNG")
            encoded = buffer.getvalue()
        else:
            encoded = encode_dib_entry(icon_image)
        entries.append((size, encoded))

    header = struct.pack("<HHH", 0, 1, len(entries))
    offset = 6 + 16 * len(entries)
    directory = bytearray()
    payload = bytearray()
    for size, encoded in entries:
        dimension = 0 if size >= 256 else size
        directory.extend(
            struct.pack(
                "<BBBBHHII",
                dimension,
                dimension,
                0,
                0,
                1,
                32,
                len(encoded),
                offset,
            )
        )
        payload.extend(encoded)
        offset += len(encoded)

    path.write_bytes(header + directory + payload)


def render_welcome_bitmap(width, height):
    image = Image.new("RGB", (width, height), BG_WINDOW)
    draw = ImageDraw.Draw(image)

    line_subtle = blend(TEXT, BG_WINDOW, 0.10)
    line_hi = blend(TEXT, BG_BASE, 0.22)
    line_slab = blend(TEXT, BG_BASE, 0.10)

    slab_box = (12, 12, width - 13, height - 13)
    draw_cut_rect(draw, slab_box, 4, BG_BASE, line_hi, 1)

    mark = render_mark(84)
    mark_x = (width - mark.width) // 2
    mark_y = 44
    image.paste(mark, (mark_x, mark_y), mark)

    rule_y = 152
    draw.line([(28, rule_y), (width - 29, rule_y)], fill=line_hi, width=1)

    accent_w = 28
    accent_x0 = (width - accent_w) // 2
    draw.line([(accent_x0, rule_y), (accent_x0 + accent_w, rule_y)], fill=PRIMARY_HOVER, width=1)

    grid_top = 176
    grid_bottom = grid_top + 108
    col_left = 28
    col_right = col_left + 108
    draw.rectangle((col_left, grid_top, col_right, grid_bottom), fill=BG_PREVIEW, outline=line_slab, width=1)

    step = 18
    for y in range(grid_top + step, grid_bottom, step):
        draw.line([(col_left + 1, y), (col_right - 1, y)], fill=line_subtle, width=1)
    for x in range(col_left + step, col_right, step):
        draw.line([(x, grid_top + 1), (x, grid_bottom - 1)], fill=line_subtle, width=1)

    inner_plate = (col_left + 18, grid_top + 27, col_right - 18, grid_bottom - 27)
    draw_cut_rect(draw, inner_plate, 4, BG_CONTROL, line_hi, 1)
    mid_y = (inner_plate[1] + inner_plate[3]) // 2
    draw.line([(inner_plate[0] + 12, mid_y), (inner_plate[2] - 12, mid_y)], fill=PRIMARY_HOVER, width=2)

    return image


def render_header_bitmap(width, height):
    image = Image.new("RGB", (width, height), BG_WINDOW)
    draw = ImageDraw.Draw(image)

    line_hi = blend(TEXT, BG_BASE, 0.22)
    draw_cut_rect(draw, (4, 4, width - 5, height - 5), 4, BG_BASE, line_hi, 1)

    mark = render_mark(37)
    mark_x = width - mark.width - 14
    mark_y = (height - mark.height) // 2
    image.paste(mark, (mark_x, mark_y), mark)

    rule_x0 = 16
    rule_x1 = mark_x - 14
    mid_y = height // 2
    draw.line([(rule_x0, mid_y), (rule_x1, mid_y)], fill=line_hi, width=1)
    draw.line([(rule_x1 - 18, mid_y), (rule_x1, mid_y)], fill=PRIMARY_HOVER, width=1)

    return image


def main():
    assets_dir = Path(__file__).resolve().parent / "assets"
    assets_dir.mkdir(parents=True, exist_ok=True)
    write_ico(assets_dir / "bloody-obs.ico", [16, 24, 32, 48, 64, 128, 256])
    render_welcome_bitmap(164, 314).save(assets_dir / "wizard_welcome.bmp", format="BMP")
    render_header_bitmap(150, 57).save(assets_dir / "wizard_header.bmp", format="BMP")


if __name__ == "__main__":
    main()
