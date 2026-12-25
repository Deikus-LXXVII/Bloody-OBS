use std::io::Cursor;

const BYTES_PER_PIXEL: usize = 4;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum AlphaEncoding {
    Premultiplied,
    Straight,
}

pub struct Rgba {
    pub width: usize,
    pub pixels: Vec<u8>,
}

fn sextet(symbol: u8) -> Option<u32> {
    let value = match symbol {
        b'A'..=b'Z' => symbol - b'A',
        b'a'..=b'z' => symbol - b'a' + 26,
        b'0'..=b'9' => symbol - b'0' + 52,
        b'+' => 62,
        b'/' => 63,
        _ => return None,
    };
    Some(u32::from(value))
}

pub fn decode_base64(text: &str) -> Option<Vec<u8>> {
    let symbols = text.trim_end_matches('=').as_bytes();
    let mut bytes = Vec::with_capacity(symbols.len() / 4 * 3 + 3);
    for group in symbols.chunks(4) {
        if group.len() == 1 {
            return None;
        }
        let mut bits = 0;
        for &symbol in group {
            bits = (bits << 6) | sextet(symbol)?;
        }
        bits <<= 6 * (4 - group.len());
        bytes.extend_from_slice(&bits.to_be_bytes()[1..group.len()]);
    }
    Some(bytes)
}

pub fn decode_png(bytes: &[u8]) -> Option<Rgba> {
    let mut decoder = png::Decoder::new(Cursor::new(bytes));
    decoder.set_transformations(png::Transformations::EXPAND | png::Transformations::STRIP_16);
    let mut reader = decoder.read_info().ok()?;
    let mut decoded = vec![0; reader.output_buffer_size()?];
    let info = reader.next_frame(&mut decoded).ok()?;
    decoded.truncate(info.buffer_size());
    let pixels = match info.color_type {
        png::ColorType::Rgba => decoded,
        png::ColorType::Rgb => decoded
            .chunks_exact(3)
            .flat_map(|rgb| [rgb[0], rgb[1], rgb[2], u8::MAX])
            .collect(),
        png::ColorType::GrayscaleAlpha => decoded
            .chunks_exact(2)
            .flat_map(|gray| [gray[0], gray[0], gray[0], gray[1]])
            .collect(),
        png::ColorType::Grayscale => decoded
            .iter()
            .flat_map(|&gray| [gray, gray, gray, u8::MAX])
            .collect(),
        png::ColorType::Indexed => return None,
    };
    Some(Rgba {
        width: info.width as usize,
        pixels,
    })
}

fn premultiplied_bgra(rgba: &[u8], encoding: AlphaEncoding) -> [u8; 4] {
    let (red, green, blue, alpha) = (rgba[0], rgba[1], rgba[2], rgba[3]);
    match encoding {
        AlphaEncoding::Premultiplied => [blue.min(alpha), green.min(alpha), red.min(alpha), alpha],
        AlphaEncoding::Straight => {
            let scale = |channel: u8| ((u16::from(channel) * u16::from(alpha) + 127) / 255) as u8;
            [scale(blue), scale(green), scale(red), alpha]
        }
    }
}

pub fn compose_bgra(
    image: &Rgba,
    encoding: AlphaEncoding,
    width: usize,
    height: usize,
    target: &mut Vec<u8>,
) {
    target.clear();
    target.resize(width * height * BYTES_PER_PIXEL, 0);
    if image.width == 0 {
        return;
    }
    let target_rows = target.chunks_exact_mut(width * BYTES_PER_PIXEL);
    let source_rows = image.pixels.chunks_exact(image.width * BYTES_PER_PIXEL);
    for (target_row, source_row) in target_rows.zip(source_rows) {
        let pixels = target_row
            .chunks_exact_mut(BYTES_PER_PIXEL)
            .zip(source_row.chunks_exact(BYTES_PER_PIXEL));
        for (bgra, rgba) in pixels {
            bgra.copy_from_slice(&premultiplied_bgra(rgba, encoding));
        }
    }
}

pub fn alpha_counts(bgra: &[u8]) -> Vec<u8> {
    let mut transparent = 0u64;
    let mut translucent = 0u64;
    for pixel in bgra.chunks_exact(BYTES_PER_PIXEL) {
        match pixel[3] {
            0 => transparent += 1,
            u8::MAX => {}
            _ => translucent += 1,
        }
    }
    [transparent.to_ne_bytes(), translucent.to_ne_bytes()].concat()
}
