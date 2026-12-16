use crate::{Shared, validate_path};
use base64::{Engine, engine::general_purpose::STANDARD};
use cap_std::fs::Dir;
use image::{
    DynamicImage, ImageDecoder, ImageError, ImageFormat, ImageReader, Limits,
    codecs::jpeg::JpegEncoder,
};
use nix::{
    fcntl::{OFlag, openat},
    sys::stat::Mode,
};
use serde_json::{Value, json};
use std::{
    fs::File,
    io::{self, BufReader, Cursor, Read, Take},
    os::fd::{AsFd, OwnedFd},
    path::Path,
    time::Duration,
};
use tokio::sync::Semaphore;

const EDGE: u32 = 384;
const MAX_SOURCE: u64 = 128 * 1024 * 1024;
const MAX_PIXELS: u64 = 32 * 1024 * 1024;
const MAX_DECODE: u64 = 160 * 1024 * 1024;
const TOO_LARGE: &str = "图片尺寸过大，无法生成缩略图";

pub(super) async fn get(app: Shared, path: String) -> io::Result<Value> {
    static SLOTS: Semaphore = Semaphore::const_new(2);
    let slot = tokio::time::timeout(Duration::from_secs(4), SLOTS.acquire())
        .await
        .map_err(|_| io::Error::other("缩略图服务繁忙，请稍后重试"))?
        .map_err(io::Error::other)?;
    tokio::task::spawn_blocking(move || {
        // Keep the permit until decoding finishes, even if the client disconnects.
        let _slot = slot;
        render(&app.root, Path::new(&path))
    })
    .await
    .map_err(|_| io::Error::other("缩略图生成失败"))?
}

fn open_source(root: &Dir, path: &Path) -> io::Result<BufReader<Take<File>>> {
    validate_path(path)?;
    // Resolve each component relative to the last opened directory. Never follow
    // a link, including one substituted between listing and opening a file.
    let mut opened: Option<OwnedFd> = None;
    let mut parts = path.components().peekable();
    while let Some(part) = parts.next() {
        let parent = opened.as_ref().map_or(root.as_fd(), AsFd::as_fd);
        let mut flags = OFlag::O_RDONLY | OFlag::O_NOFOLLOW | OFlag::O_CLOEXEC | OFlag::O_NONBLOCK;
        if parts.peek().is_some() {
            flags |= OFlag::O_DIRECTORY;
        }
        opened = Some(openat(parent, part.as_os_str(), flags, Mode::empty())?);
    }
    let file = File::from(opened.ok_or_else(|| io::Error::other("需要普通文件"))?);
    let meta = file.metadata()?;
    if !meta.is_file() {
        return Err(io::Error::other("需要普通文件"));
    }
    if meta.len() > MAX_SOURCE {
        return Err(io::Error::other("缩略图源文件不能超过 128 MiB"));
    }
    // Bound reads even when a file grows during decoding. Avoid buffering an
    // extra copy of the entire source for codecs that already do this.
    Ok(BufReader::new(file.take(meta.len())))
}

fn image_error(err: ImageError) -> io::Error {
    io::Error::other(match err {
        ImageError::Limits(_) => TOO_LARGE,
        ImageError::Unsupported(_) => "不支持的图片格式",
        _ => "图片解码或缩放失败",
    })
}

fn render(root: &Dir, path: &Path) -> io::Result<Value> {
    let mut reader = ImageReader::new(open_source(root, path)?).with_guessed_format()?;
    let mut limits = Limits::default();
    limits.max_image_width = Some(16_384);
    limits.max_image_height = Some(16_384);
    limits.max_alloc = Some(MAX_DECODE);
    reader.limits(limits.clone());
    let mut decoder = reader.into_decoder().map_err(image_error)?;
    let (width, height) = decoder.dimensions();
    if width == 0 || height == 0 || u64::from(width) * u64::from(height) > MAX_PIXELS {
        return Err(io::Error::other(TOO_LARGE));
    }
    // Account for the output pixels before giving the decoder its working budget.
    limits.reserve(decoder.total_bytes()).map_err(image_error)?;
    decoder.set_limits(limits).map_err(image_error)?;
    let orientation = decoder.orientation().map_err(image_error)?;
    let image = DynamicImage::from_decoder(decoder).map_err(image_error)?;
    let mut preview = if width.max(height) > EDGE {
        image.thumbnail(EDGE, EDGE)
    } else {
        image
    };
    preview.apply_orientation(orientation);

    let mut data = Vec::new();
    if preview.color().has_alpha() {
        DynamicImage::ImageRgba8(preview.into_rgba8())
            .write_to(&mut Cursor::new(&mut data), ImageFormat::Png)
            .map_err(image_error)?;
    } else {
        JpegEncoder::new_with_quality(&mut data, 82)
            .encode_image(&preview.into_rgb8())
            .map_err(image_error)?;
    }
    Ok(json!({"data": STANDARD.encode(data)}))
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::{Frame, Rgba, RgbaImage, codecs::gif::GifEncoder};

    fn with_dir(test: impl FnOnce(&Dir)) {
        let dir = std::env::temp_dir().join(format!("thumbnail-{}", crate::random_id()));
        std::fs::create_dir(&dir).unwrap();
        let root = Dir::open_ambient_dir(&dir, cap_std::ambient_authority()).unwrap();
        test(&root);
        root.remove_open_dir_all().unwrap();
    }

    fn output(root: &Dir, path: &str, format: ImageFormat) -> DynamicImage {
        let reply = render(root, Path::new(path)).unwrap();
        let bytes = STANDARD.decode(reply["data"].as_str().unwrap()).unwrap();
        assert_eq!(image::guess_format(&bytes).unwrap(), format);
        image::load_from_memory(&bytes).unwrap()
    }

    #[test]
    fn scales_proportionally_and_keeps_small_transparent_images() {
        with_dir(|root| {
            root.create_dir("photos").unwrap();
            let mut bytes = Cursor::new(Vec::new());
            DynamicImage::new_rgb8(400, 800)
                .write_to(&mut bytes, ImageFormat::Jpeg)
                .unwrap();
            root.write("photos/portrait.jpg", bytes.into_inner())
                .unwrap();
            let result = output(root, "photos/portrait.jpg", ImageFormat::Jpeg);
            assert_eq!((result.width(), result.height()), (192, EDGE));

            let mut bytes = Cursor::new(Vec::new());
            let small = RgbaImage::from_pixel(9, 5, Rgba([51, 82, 255, 49]));
            small.write_to(&mut bytes, ImageFormat::Png).unwrap();
            root.write("small.png", bytes.into_inner()).unwrap();
            assert_eq!(
                output(root, "small.png", ImageFormat::Png).into_rgba8(),
                small
            );
        });
    }

    #[test]
    fn decodes_only_the_first_frame_and_checks_declared_dimensions() {
        with_dir(|root| {
            let mut bytes = Vec::new();
            {
                let mut encoder = GifEncoder::new(&mut bytes);
                for color in [[255, 0, 0, 255], [0, 0, 255, 255]] {
                    let frame = Frame::new(RgbaImage::from_pixel(2, 2, Rgba(color)));
                    encoder.encode_frame(frame).unwrap();
                }
            }
            root.write("animated.gif", &bytes).unwrap();
            let pixel = output(root, "animated.gif", ImageFormat::Png).into_rgba8();
            assert_eq!(pixel[(0, 0)], Rgba([255, 0, 0, 255]));

            // The GIF logical screen size precedes frame data. Reject this
            // large canvas without allocating its pixels.
            for [width, height] in [[8192u16, 8192], [16_385, 2]] {
                bytes[6..8].copy_from_slice(&width.to_le_bytes());
                bytes[8..10].copy_from_slice(&height.to_le_bytes());
                root.write("oversized.gif", &bytes).unwrap();
                assert_eq!(
                    render(root, Path::new("oversized.gif"))
                        .unwrap_err()
                        .to_string(),
                    TOO_LARGE
                );
            }
        });
    }

    #[test]
    fn enforces_workspace_and_size_limits_without_following_links() {
        with_dir(|root| {
            root.create_dir("photos").unwrap();
            root.write("photos/file", b"not an image").unwrap();
            root.symlink("photos/file", "link").unwrap();
            root.symlink("photos", "alias").unwrap();
            for path in [
                "",
                ".",
                "../file",
                "/etc/passwd",
                ".api-ssh/file",
                ".api-part-test",
                "photos",
                "link",
                "alias/file",
            ] {
                assert!(open_source(root, Path::new(path)).is_err(), "{path}");
            }
            root.create("large")
                .unwrap()
                .set_len(MAX_SOURCE + 1)
                .unwrap();
            assert!(
                open_source(root, Path::new("large"))
                    .unwrap_err()
                    .to_string()
                    .contains("128 MiB")
            );
            let err = render(root, Path::new("photos/file")).unwrap_err();
            assert_eq!(err.to_string(), "不支持的图片格式");
        });
    }
}
