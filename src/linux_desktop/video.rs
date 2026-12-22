//! A single encoder per connection. Do not discard encoded P frames: the next
//! access unit can reference them. Backpressure is applied before capture.
use crate::native_desktop::{SessionSettings, VideoCodec};
use image::{ExtendedColorType, RgbaImage, codecs::jpeg::JpegEncoder, imageops};
use openh264::{
    OpenH264API,
    encoder::{BitRate, Encoder, EncoderConfig, FrameRate, FrameType, IntraFramePeriod, UsageType},
    formats::{BgraSliceU8, YUVBuffer},
};
use std::io;

pub(super) struct Video {
    pub size: (u32, u32),
    encoder: Option<Encoder>,
    sequence: u32,
}

fn dimensions((w, h): (u32, u32), settings: SessionSettings) -> (u32, u32) {
    let mut scale = 1.0_f64;
    for (limit, pixels) in [(settings.width, w), (settings.height, h)] {
        if limit > 0 {
            scale = scale.min(limit as f64 / pixels as f64);
        }
    }
    // OpenH264 supports up to 3840x2160 in either orientation. I420 needs
    // even dimensions. Avoid upscaling small displays or odd-sized windows.
    if settings.codec == VideoCodec::H264 {
        scale = scale
            .min(3840.0 / w.max(h) as f64)
            .min(2160.0 / w.min(h) as f64);
    }
    let fit = |n: u32| {
        let pixels = (n as f64 * scale).round() as u32;
        if settings.codec == VideoCodec::H264 {
            pixels & !1
        } else {
            pixels
        }
    };
    (fit(w), fit(h))
}

fn h264((w, h): (u32, u32), fps: u32) -> Result<Encoder, openh264::Error> {
    let bitrate = (w * h * fps / 10).clamp(400_000, 8_000_000);
    let config = EncoderConfig::new()
        .usage_type(UsageType::ScreenContentRealTime)
        .bitrate(BitRate::from_bps(bitrate))
        .max_frame_rate(FrameRate::from_hz(fps as f32))
        .intra_frame_period(IntraFramePeriod::from_num_frames(fps * 3))
        .adaptive_quantization(false)
        .background_detection(false)
        .skip_frames(true);
    Encoder::with_api_config(OpenH264API::from_source(), config)
}

impl Video {
    pub fn new(source: (u32, u32), settings: SessionSettings) -> io::Result<Self> {
        let size = dimensions(source, settings);
        if size.0 < 2 || size.1 < 2 {
            return Err(io::Error::other("Linux 桌面尺寸无效"));
        }
        let encoder = match settings.codec {
            VideoCodec::H264 => h264(size, settings.fps).ok(),
            VideoCodec::Jpeg => None,
        };
        Ok(Self {
            size,
            encoder,
            sequence: 0,
        })
    }

    pub fn first_frame(&self) -> bool {
        self.sequence == 1
    }

    pub fn codec(&self) -> VideoCodec {
        if self.encoder.is_some() {
            VideoCodec::H264
        } else {
            VideoCodec::Jpeg
        }
    }

    // X11's usual ZPixmap layout is BGRX. Each channel is sampled independently;
    // the unused fourth byte is ignored by both encoders.
    pub fn encode(
        &mut self,
        source: (u32, u32),
        data: Vec<u8>,
        idr: bool,
    ) -> io::Result<Option<Vec<u8>>> {
        let (w, h) = self.size;
        let image = RgbaImage::from_raw(source.0, source.1, data)
            .ok_or_else(|| io::Error::other("X11 画面数据不完整"))?;
        let pixels = if source == self.size {
            image
        } else {
            imageops::thumbnail(&image, w, h)
        };
        let mut payload = vec![4];
        for n in [self.sequence + 1, w, h] {
            payload.extend_from_slice(&n.to_be_bytes());
        }
        if let Some(encoder) = &mut self.encoder {
            if idr && self.sequence > 0 {
                encoder.force_intra_frame();
            }
            let bgra = BgraSliceU8::new(&pixels, (w as usize, h as usize));
            let yuv = YUVBuffer::from_bgra8_source(bgra);
            if let Ok(unit) = encoder.encode(&yuv) {
                if matches!(unit.frame_type(), FrameType::Skip) && self.sequence > 0 {
                    return Ok(None);
                }
                unit.write_vec(&mut payload);
                if payload.len() > 13 {
                    self.sequence += 1;
                    return Ok(Some(payload));
                }
            }
            // The native encoder initializes on its first encode. Only switch
            // codecs before hello; after that the client needs a new session.
            if self.sequence != 0 {
                return Err(io::Error::other("Linux 桌面 H.264 编码失败"));
            }
            self.encoder = None;
        }
        payload[0] = 2;
        let rgb: Vec<u8> = pixels
            .chunks_exact(4)
            .flat_map(|p| [p[2], p[1], p[0]])
            .collect();
        JpegEncoder::new_with_quality(&mut payload, 75)
            .encode(&rgb, w, h, ExtendedColorType::Rgb8)
            .map_err(io::Error::other)?;
        self.sequence += 1;
        Ok(Some(payload))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use openh264::{decoder::Decoder, formats::YUVSource, nal_units};

    #[test]
    fn h264_fits_portrait_ultrawide_and_odd_sizes() {
        let settings =
            SessionSettings::resolve(Some(1280), Some(720), Some(8), Some("h264")).unwrap();
        assert_eq!(dimensions((2560, 1440), settings), (1280, 720));
        assert_eq!(dimensions((1080, 1920), settings), (404, 720));
        assert_eq!(dimensions((639, 479), settings), (638, 478));
        let native = SessionSettings::resolve(Some(0), Some(0), Some(8), Some("h264")).unwrap();
        assert_eq!(dimensions((7680, 2160), native), (3840, 1080));
        assert_eq!(dimensions((4320, 7680), native), (2160, 3840));
    }

    #[test]
    fn first_and_requested_idr_are_independently_decodable_with_delta_between() {
        let settings =
            SessionSettings::resolve(Some(320), Some(240), Some(15), Some("h264")).unwrap();
        let mut video = Video::new((640, 480), settings).unwrap();
        let mut pixels = [0, 0, 224, 0].repeat(640 * 480);
        let mut decoder = Decoder::new().unwrap();
        for i in 1..=3 {
            if i == 2 {
                pixels[..640 * 4 * 8].fill(0);
            }
            let frame = video
                .encode((640, 480), pixels.clone(), i == 3)
                .unwrap()
                .unwrap();
            assert_eq!(video.codec(), VideoCodec::H264);
            assert_eq!(&frame[..13], &[4, 0, 0, 0, i, 0, 0, 1, 64, 0, 0, 0, 240]);
            let unit = &frame[13..];
            let types: Vec<_> = nal_units(unit).map(|n| n[3] & 31).collect();
            if i == 2 {
                assert!(types.contains(&1), "{types:?}");
            } else {
                assert!([7, 8, 5].iter().all(|t| types.contains(t)), "{types:?}");
                decoder = Decoder::new().unwrap();
            }
            let picture = decoder.decode(unit).unwrap().unwrap();
            assert_eq!(picture.dimensions(), (320, 240));
            let mut rgb = vec![0; picture.rgb8_len()];
            picture.write_rgb8(&mut rgb);
            let center = &rgb[320 * 120 * 3..];
            assert!(center[0] > 180 && center[2] < 40, "{:?}", &center[..3]);
        }
    }

    #[test]
    fn jpeg_preserves_bgrx_colors_and_odd_dimensions() {
        let settings = SessionSettings::resolve(Some(0), Some(0), Some(8), None).unwrap();
        let mut video = Video::new((63, 47), settings).unwrap();
        let frame = video
            .encode((63, 47), [240, 0, 0, 0].repeat(63 * 47), false)
            .unwrap()
            .unwrap();
        assert_eq!(&frame[..13], &[2, 0, 0, 0, 1, 0, 0, 0, 63, 0, 0, 0, 47]);
        let image = image::load_from_memory(&frame[13..]).unwrap().into_rgb8();
        assert_eq!(image.dimensions(), (63, 47));
        let color = image.get_pixel(0, 0);
        assert!(color[0] < 20 && color[2] > 210);
    }
}
