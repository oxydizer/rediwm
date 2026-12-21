/* Decode only the first graphic through giflib. Do not slurp animation frames. */
#include <gif_lib.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct { const uint8_t *data; size_t remaining; } Reader;
typedef struct { uint32_t *pixels; int w, h, src_w, src_h; } Raster;

static int pull(GifFileType *file, GifByteType *out, int length) {
    Reader *reader = file->UserData;
    if (length <= 0) return 0;
    size_t count = (size_t)length < reader->remaining ? (size_t)length : reader->remaining;
    memcpy(out, reader->data, count);
    reader->data += count;
    reader->remaining -= count;
    return (int)count;
}

static uint32_t rgb(GifColorType color) {
    return 0xff000000u | (uint32_t)color.Red << 16 | (uint32_t)color.Green << 8 | color.Blue;
}

int rediwm_gif_decode(const uint8_t *input, size_t length, int bw, int bh, int64_t limit, Raster *out) {
    if (length < 6 || (memcmp(input, "GIF87a", 6) && memcmp(input, "GIF89a", 6))) return 1;
    if (bw < 0 || bh < 0 || (!bw != !bh)) return 3;
    Reader reader = { input, length };
    GifFileType *gif = DGifOpen(&reader, pull, NULL);
    if (!gif) return 3;
    int status = 3, transparent = -1;
    uint32_t *pixels = NULL;
    GifPixelType *row = NULL;
    const int sw = gif->SWidth, sh = gif->SHeight;
    if (sw <= 0 || sh <= 0) goto done;
    if (sw > 32768 || sh > 32768 || (int64_t)sw * sh > limit) { status = 2; goto done; }

    GifRecordType record = UNDEFINED_RECORD_TYPE;
    while (DGifGetRecordType(gif, &record) == GIF_OK) {
        if (record == IMAGE_DESC_RECORD_TYPE) break;
        if (record != EXTENSION_RECORD_TYPE) goto done;
        int kind;
        GifByteType *block;
        if (DGifGetExtension(gif, &kind, &block) != GIF_OK) goto done;
        /* Plain text is itself a graphic; let the legacy loader decide. */
        if (kind == PLAINTEXT_EXT_FUNC_CODE) { status = 1; goto done; }
        if (kind == GRAPHICS_EXT_FUNC_CODE) {
            if (!block || block[0] != 4) goto done;
            transparent = (block[1] & 1) ? block[4] : -1;
        }
        while (block) if (DGifGetExtensionNext(gif, &block) != GIF_OK) goto done;
    }
    if (record != IMAGE_DESC_RECORD_TYPE || DGifGetImageDesc(gif) != GIF_OK) goto done;
    const GifImageDesc im = gif->Image;
    const ColorMapObject *colors = im.ColorMap ? im.ColorMap : gif->SColorMap;
    if (!colors || im.Width <= 0 || im.Height <= 0 || im.Left > sw || im.Top > sh ||
        im.Width > sw - im.Left || im.Height > sh - im.Top) goto done;
    int w = sw, h = sh;
    if (bw > 0 && (sw > bw || sh > bh)) {
        if ((int64_t)bw * sh <= (int64_t)bh * sw) {
            w = bw;
            h = (int)(((int64_t)sh * w + sw / 2) / sw);
            if (h == 0) h = 1;
        } else {
            h = bh;
            w = (int)(((int64_t)sw * h + sh / 2) / sh);
            if (w == 0) w = 1;
        }
    }
    pixels = malloc((size_t)w * h * sizeof *pixels);
    row = malloc((size_t)im.Width);
    if (!pixels || !row) { status = 4; goto done; }
    uint32_t background = 0;
    if (transparent < 0 && gif->SColorMap && gif->SBackGroundColor < gif->SColorMap->ColorCount)
        background = rgb(gif->SColorMap->Colors[gif->SBackGroundColor]);
    for (size_t i = 0; i < (size_t)w * h; ++i) pixels[i] = background;
    const int starts[] = { 0, 4, 2, 1 }, steps[] = { 8, 8, 4, 2 };
    for (int pass = 0; pass < (im.Interlace ? 4 : 1); ++pass) {
        for (int y = starts[pass]; y < im.Height; y += im.Interlace ? steps[pass] : 1) {
            if (DGifGetLine(gif, row, im.Width) != GIF_OK) goto done;
            for (int x = 0; x < im.Width; ++x)
                if (row[x] != transparent && row[x] >= colors->ColorCount) goto done;
            const int sy = y + im.Top;
            const int dy = (int)(((int64_t)sy * h + sh - 1) / sh);
            if (dy >= h || (int)((int64_t)dy * sh / h) != sy) continue;
            for (int dx = 0; dx < w; ++dx) {
                const int sx = (int)((int64_t)dx * sw / w) - im.Left;
                if (sx >= 0 && sx < im.Width && row[sx] != transparent)
                    pixels[(size_t)dy * w + dx] = rgb(colors->Colors[row[sx]]);
            }
        }
    }
    *out = (Raster){ pixels, w, h, sw, sh };
    pixels = NULL;
    status = 0;
done:
    free(row);
    free(pixels);
    DGifCloseFile(gif, NULL);
    return status;
}
