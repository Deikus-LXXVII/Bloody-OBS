use std::io::Cursor;

const BYTES_PER_PIXEL: usize = 4;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum AlphaEncoding {
    Premultiplied,
    Straight,
}

const INVALID_SYMBOL: u8 = 0xFF;
const SEXTETS: [u8; 256] = sextet_table();

const fn sextet_table() -> [u8; 256] {
    let alphabet = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut table = [INVALID_SYMBOL; 256];
    let mut value = 0;
    while value < alphabet.len() {
        table[alphabet[value] as usize] = value as u8;
        value += 1;
    }
    table
}

fn sextets<const COUNT: usize>(symbols: [u8; COUNT]) -> Option<[u8; COUNT]> {
    let values = symbols.map(|symbol| SEXTETS[usize::from(symbol)]);
    let all_bits = values.iter().fold(0, |bits, value| bits | value);
    (all_bits < 64).then_some(values)
}

pub fn decode_base64(text: &[u8], bytes: &mut Vec<u8>) -> bool {
    let padding = text.iter().rev().take_while(|&&symbol| symbol == b'=');
    let symbols = &text[..text.len() - padding.count()];
    let (groups, tail) = symbols.as_chunks::<4>();
    bytes.resize(groups.len() * 3, 0);
    for (target, group) in bytes.as_chunks_mut::<3>().0.iter_mut().zip(groups) {
        let Some([first, second, third, fourth]) = sextets(*group) else {
            return false;
        };
        *target = [
            (first << 2) | (second >> 4),
            (second << 4) | (third >> 2),
            (third << 6) | fourth,
        ];
    }
    match *tail {
        [] => true,
        [first, second] => sextets([first, second])
            .map(|[first, second]| bytes.push((first << 2) | (second >> 4)))
            .is_some(),
        [first, second, third] => sextets([first, second, third])
            .map(|[first, second, third]| {
                bytes.extend([(first << 2) | (second >> 4), (second << 4) | (third >> 2)]);
            })
            .is_some(),
        _ => false,
    }
}

#[derive(Clone, Copy)]
enum PixelLayout {
    Rgba,
    Rgb,
    GrayAlpha,
    Gray,
}

impl PixelLayout {
    fn of(color: png::ColorType) -> Option<Self> {
        match color {
            png::ColorType::Rgba => Some(Self::Rgba),
            png::ColorType::Rgb => Some(Self::Rgb),
            png::ColorType::GrayscaleAlpha => Some(Self::GrayAlpha),
            png::ColorType::Grayscale => Some(Self::Gray),
            png::ColorType::Indexed => None,
        }
    }

    fn channels(self) -> usize {
        match self {
            Self::Rgba => 4,
            Self::Rgb => 3,
            Self::GrayAlpha => 2,
            Self::Gray => 1,
        }
    }
}

#[derive(Clone, Copy)]
struct Shape {
    width: usize,
    height: usize,
    layout: PixelLayout,
}

#[derive(Default)]
pub struct FrameDecoder {
    compressed: Vec<u8>,
    pixels: Vec<u8>,
    shape: Option<Shape>,
}

impl FrameDecoder {
    pub fn has_frame(&self) -> bool {
        self.shape.is_some()
    }

    pub fn decode_frame(&mut self, base64: &[u8]) -> bool {
        let mut compressed = std::mem::take(&mut self.compressed);
        let decoded = decode_base64(base64, &mut compressed) && self.decode_png(&compressed);
        self.compressed = compressed;
        decoded
    }

    pub fn decode_png(&mut self, bytes: &[u8]) -> bool {
        self.try_decode_png(bytes).is_some()
    }

    fn try_decode_png(&mut self, bytes: &[u8]) -> Option<()> {
        let mut decoder = png::Decoder::new(Cursor::new(bytes));
        decoder.set_transformations(png::Transformations::EXPAND | png::Transformations::STRIP_16);
        decoder.ignore_checksums(true);
        let mut reader = decoder.read_info().ok()?;
        let layout = PixelLayout::of(reader.output_color_type().0)?;
        let size = reader.output_buffer_size()?;
        self.shape = None;
        self.pixels.resize(size, 0);
        let info = reader.next_frame(&mut self.pixels).ok()?;
        self.shape = Some(Shape {
            width: info.width as usize,
            height: info.height as usize,
            layout,
        });
        Some(())
    }

    pub fn compose_bgra(
        &self,
        encoding: AlphaEncoding,
        width: usize,
        target: &mut [u8],
        stride: usize,
    ) {
        let row_bytes = width * BYTES_PER_PIXEL;
        let mut source_rows = self
            .shape
            .iter()
            .flat_map(|shape| self.rows(*shape).map(|row| (shape.layout, row)));
        for target_row in target.chunks_mut(stride) {
            let target_row = &mut target_row[..row_bytes];
            let painted = source_rows.next().map_or(0, |(layout, row)| match layout {
                PixelLayout::Rgba => compose_row(row, target_row, encoding, |&rgba| rgba),
                PixelLayout::Rgb => compose_row(row, target_row, encoding, |&[red, green, blue]| {
                    [red, green, blue, u8::MAX]
                }),
                PixelLayout::GrayAlpha => {
                    compose_row(row, target_row, encoding, |&[gray, alpha]| {
                        [gray, gray, gray, alpha]
                    })
                }
                PixelLayout::Gray => compose_row(row, target_row, encoding, |&[gray]| {
                    [gray, gray, gray, u8::MAX]
                }),
            });
            target_row[painted * BYTES_PER_PIXEL..].fill(0);
        }
    }

    fn rows(&self, shape: Shape) -> impl Iterator<Item = &[u8]> {
        let row_bytes = (shape.width * shape.layout.channels()).max(1);
        self.pixels.chunks_exact(row_bytes).take(shape.height)
    }

    pub fn alpha_counts(&self, width: usize, height: usize) -> Option<Vec<u8>> {
        let shape = self.shape?;
        let channels = shape.layout.channels();
        let mut transparent = 0u64;
        let mut translucent = 0u64;
        let mut covered = 0u64;
        for row in self.rows(shape).take(height) {
            for pixel in row.chunks_exact(channels).take(width) {
                covered += 1;
                let alpha = match shape.layout {
                    PixelLayout::Rgba | PixelLayout::GrayAlpha => pixel[channels - 1],
                    PixelLayout::Rgb | PixelLayout::Gray => u8::MAX,
                };
                match alpha {
                    0 => transparent += 1,
                    u8::MAX => {}
                    _ => translucent += 1,
                }
            }
        }
        transparent += (width * height) as u64 - covered;
        Some([transparent.to_ne_bytes(), translucent.to_ne_bytes()].concat())
    }

    pub fn first_red_and_alpha(&self) -> Option<(u8, u8)> {
        let shape = self.shape?;
        let red = *self.pixels.first()?;
        match shape.layout {
            PixelLayout::Rgba | PixelLayout::GrayAlpha => {
                Some((red, *self.pixels.get(shape.layout.channels() - 1)?))
            }
            PixelLayout::Rgb | PixelLayout::Gray => Some((red, u8::MAX)),
        }
    }
}

fn compose_row<const CHANNELS: usize>(
    source: &[u8],
    target: &mut [u8],
    encoding: AlphaEncoding,
    expand: impl Fn(&[u8; CHANNELS]) -> [u8; 4],
) -> usize {
    let source = source.as_chunks::<CHANNELS>().0;
    let target = target.as_chunks_mut::<BYTES_PER_PIXEL>().0;
    for (bgra, pixel) in target.iter_mut().zip(source) {
        *bgra = premultiplied_bgra(expand(pixel), encoding);
    }
    source.len().min(target.len())
}

fn premultiplied_bgra([red, green, blue, alpha]: [u8; 4], encoding: AlphaEncoding) -> [u8; 4] {
    match encoding {
        AlphaEncoding::Premultiplied => [blue.min(alpha), green.min(alpha), red.min(alpha), alpha],
        AlphaEncoding::Straight => {
            let scale = |channel: u8| ((u16::from(channel) * u16::from(alpha) + 127) / 255) as u8;
            [scale(blue), scale(green), scale(red), alpha]
        }
    }
}
