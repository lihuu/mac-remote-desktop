//! 像素格式转换：BGRA8 → NV12（BT.709 有限范围）。
//!
//! WGC 交付的是 BGRA8，HEVC 硬件编码器吃 NV12。转换按 2×2 块做色度下采样，
//! 用整数系数避免浮点误差与额外开销；逐行并行。

use rayon::prelude::*;

/// 目标 Y 平面尺寸。
pub fn nv12_len(width: usize, height: usize) -> usize {
    width * height + width * height / 2
}

/// `src` 是 `height` 行、每行 `pitch` 字节的 BGRA8；`dst` 至少 `nv12_len` 字节。
pub fn bgra_to_nv12(src: &[u8], pitch: usize, width: usize, height: usize, dst: &mut [u8]) {
    debug_assert!(width % 2 == 0 && height % 2 == 0);
    debug_assert!(src.len() >= pitch * height);
    debug_assert!(dst.len() >= nv12_len(width, height));

    let (y_plane, uv_plane) = dst.split_at_mut(width * height);

    y_plane
        .par_chunks_mut(width)
        .enumerate()
        .for_each(|(y, row)| {
            let src_row = &src[y * pitch..y * pitch + width * 4];
            for (x, pixel) in src_row.chunks_exact(4).enumerate() {
                let b = i32::from(pixel[0]);
                let g = i32::from(pixel[1]);
                let r = i32::from(pixel[2]);
                row[x] = clamp_y(16 + ((47 * r + 157 * g + 16 * b) >> 8));
            }
        });

    uv_plane
        .par_chunks_mut(width)
        .enumerate()
        .for_each(|(uv_y, row)| {
            let y0 = uv_y * 2;
            let top = &src[y0 * pitch..y0 * pitch + width * 4];
            let bottom = &src[(y0 + 1) * pitch..(y0 + 1) * pitch + width * 4];
            for x2 in 0..width / 2 {
                let base = x2 * 8;
                let mut sum_b = 0i32;
                let mut sum_g = 0i32;
                let mut sum_r = 0i32;
                for pixel in [
                    &top[base..base + 4],
                    &top[base + 4..base + 8],
                    &bottom[base..base + 4],
                    &bottom[base + 4..base + 8],
                ] {
                    sum_b += i32::from(pixel[0]);
                    sum_g += i32::from(pixel[1]);
                    sum_r += i32::from(pixel[2]);
                }
                let b = sum_b >> 2;
                let g = sum_g >> 2;
                let r = sum_r >> 2;
                let u = 128 + ((-26 * r - 86 * g + 112 * b) >> 8);
                let v = 128 + ((112 * r - 102 * g - 10 * b) >> 8);
                row[x2 * 2] = clamp_uv(u);
                row[x2 * 2 + 1] = clamp_uv(v);
            }
        });
}

fn clamp_y(value: i32) -> u8 {
    value.clamp(16, 235) as u8
}

fn clamp_uv(value: i32) -> u8 {
    value.clamp(16, 240) as u8
}

#[cfg(test)]
mod tests {
    use super::*;

    fn solid(width: usize, height: usize, b: u8, g: u8, r: u8) -> Vec<u8> {
        let mut src = Vec::with_capacity(width * height * 4);
        for _ in 0..width * height {
            src.extend_from_slice(&[b, g, r, 255]);
        }
        src
    }

    #[test]
    fn white_maps_to_235_and_neutral_chroma() {
        let (w, h) = (4, 4);
        let src = solid(w, h, 255, 255, 255);
        let mut dst = vec![0u8; nv12_len(w, h)];
        bgra_to_nv12(&src, w * 4, w, h, &mut dst);
        assert!(dst[..w * h].iter().all(|&y| y == 235));
        assert!(dst[w * h..].iter().all(|&c| c == 128));
    }

    #[test]
    fn black_maps_to_16() {
        let (w, h) = (4, 4);
        let src = solid(w, h, 0, 0, 0);
        let mut dst = vec![0u8; nv12_len(w, h)];
        bgra_to_nv12(&src, w * 4, w, h, &mut dst);
        assert!(dst[..w * h].iter().all(|&y| y == 16));
        assert!(dst[w * h..].iter().all(|&c| c == 128));
    }

    #[test]
    fn pure_red_has_high_cr() {
        let (w, h) = (2, 2);
        let src = solid(w, h, 0, 0, 255);
        let mut dst = vec![0u8; nv12_len(w, h)];
        bgra_to_nv12(&src, w * 4, w, h, &mut dst);
        assert_eq!(dst[0], 62);
        assert_eq!(dst[w * h], 102); // U
        assert_eq!(dst[w * h + 1], 239); // V
    }

    #[test]
    fn row_padding_is_honored() {
        let (w, h) = (2, 2);
        let pitch = w * 4 + 16;
        let mut src = vec![0xEEu8; pitch * h];
        for y in 0..h {
            for x in 0..w {
                let offset = y * pitch + x * 4;
                src[offset..offset + 4].copy_from_slice(&[255, 255, 255, 255]);
            }
        }
        let mut dst = vec![0u8; nv12_len(w, h)];
        bgra_to_nv12(&src, pitch, w, h, &mut dst);
        assert!(dst[..w * h].iter().all(|&y| y == 235));
    }
}
