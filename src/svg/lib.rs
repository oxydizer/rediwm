//! Private ABI for ui/svg.zig. The stock C API cannot disable local image
//! resolution. Never let an icon, cursor or theme open a file by reference.
use resvg::{tiny_skia, usvg};
use std::{
    borrow::Cow,
    ffi::CStr,
    io::Read,
    os::raw::c_char,
    panic::{catch_unwind, AssertUnwindSafe},
    ptr, slice,
};

fn xml_text(bytes: &[u8]) -> Option<Cow<'_, str>> {
    let (bytes, little_endian) = match bytes {
        [0xff, 0xfe, rest @ ..] => (rest, true),
        [0xfe, 0xff, rest @ ..] => (rest, false),
        _ => return std::str::from_utf8(bytes).ok().map(Cow::Borrowed),
    };
    let units = bytes.chunks_exact(2);
    if !units.remainder().is_empty() {
        return None;
    }

    // librsvg accepted both XML-defined UTF-16 byte orders. Normalize them
    // before handing the document to the UTF-8-only XML parser.
    let utf16: Vec<_> = units
        .map(|pair| {
            let pair = [pair[0], pair[1]];
            if little_endian {
                u16::from_le_bytes(pair)
            } else {
                u16::from_be_bytes(pair)
            }
        })
        .collect();
    String::from_utf16(&utf16).ok().map(Cow::Owned)
}

fn parse(bytes: &[u8]) -> Option<usvg::Tree> {
    // A compressed SVG must respect the same size limit as a regular icon.
    const MAX_SVG_BYTES: usize = 16 << 20;
    let mut decoded = Vec::new();
    let xml = if bytes.starts_with(&[0x1f, 0x8b]) {
        flate2::read::GzDecoder::new(bytes)
            .take(MAX_SVG_BYTES as u64 + 1)
            .read_to_end(&mut decoded)
            .ok()?;
        decoded.as_slice()
    } else {
        bytes
    };
    if xml.len() > MAX_SVG_BYTES {
        return None;
    }
    // Match usvg's parser options so older icons with a DOCTYPE still work.
    let parsing = usvg::roxmltree::ParsingOptions {
        allow_dtd: true,
        ..Default::default()
    };
    let xml = xml_text(xml)?;
    if xml.len() > MAX_SVG_BYTES {
        return None;
    }
    let document = usvg::roxmltree::Document::parse_with_options(xml.as_ref(), parsing).ok()?;
    let mut options = usvg::Options::default();
    options.image_href_resolver.resolve_string = Box::new(|_, _| None);
    // Use the same face in sandboxed and unsandboxed clients. Avoid
    // building a font database for the usual path-only artwork.
    if document.descendants().any(|node| node.has_tag_name("text")) {
        let font = include_bytes!("../../assets/fonts/Manrope-VariableFont_wght.ttf");
        let db = options.fontdb_mut();
        db.load_font_data(font.to_vec());
        db.set_sans_serif_family("Manrope");
        options.font_family = "Manrope".into();
    }
    usvg::Tree::from_xmltree(&document, &options).ok()
}

/// # Safety
/// `data` must be readable for `len` bytes during this call. A non-null result
/// owns its parsed data and must be released once with rediwm_svg_destroy.
#[no_mangle]
pub unsafe extern "C" fn rediwm_svg_parse(data: *const u8, len: usize) -> *mut usvg::Tree {
    let bytes = slice::from_raw_parts(data, len);
    catch_unwind(|| parse(bytes))
        .ok()
        .flatten()
        .map_or(ptr::null_mut(), |tree| Box::into_raw(Box::new(tree)))
}

/// # Safety
/// Pass a live tree returned by rediwm_svg_parse with no outstanding borrows.
#[no_mangle]
pub unsafe extern "C" fn rediwm_svg_destroy(tree: *mut usvg::Tree) {
    drop(Box::from_raw(tree));
}

/// # Safety
/// The tree is live and both output pointers are valid and distinct.
#[no_mangle]
pub unsafe extern "C" fn rediwm_svg_dimensions(tree: &usvg::Tree, w: &mut u32, h: &mut u32) {
    let size = tree.size().to_int_size();
    *w = size.width();
    *h = size.height();
}

/// # Safety
/// The tree must be live. The caller exclusively owns a zeroed, tightly
/// packed RGBA buffer of `len` bytes for the duration of this call.
#[no_mangle]
pub unsafe extern "C" fn rediwm_svg_render(
    tree: &usvg::Tree,
    pixels: *mut u8,
    len: usize,
    w: u32,
    h: u32,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        let bytes = slice::from_raw_parts_mut(pixels, len);
        let Some(mut output) = tiny_skia::PixmapMut::from_bytes(bytes, w, h) else {
            return false;
        };
        let size = tree.size();
        let w = w as f32;
        let h = h as f32;
        let scale = (w / size.width()).min(h / size.height());
        let x = (w - size.width() * scale) / 2.0;
        let y = (h - size.height() * scale) / 2.0;
        let transform = tiny_skia::Transform::from_row(scale, 0.0, 0.0, scale, x, y);
        resvg::render(tree, transform, &mut output);
        true
    }))
    .unwrap_or(false)
}

/// The cursor generator rotates a group about its original logical center.
///
/// # Safety
/// Pass a live tree, a NUL-terminated ID and two distinct output pointers.
#[no_mangle]
pub unsafe extern "C" fn rediwm_svg_center(
    tree: &usvg::Tree,
    id: *const c_char,
    x: &mut f64,
    y: &mut f64,
) -> bool {
    let Ok(name) = CStr::from_ptr(id).to_str() else {
        return false;
    };
    let Some(node) = tree.node_by_id(name) else {
        return false;
    };
    let bounds = node.abs_bounding_box();
    *x = f64::from(bounds.x() + bounds.width() * 0.5);
    *y = f64::from(bounds.y() + bounds.height() * 0.5);
    true
}
