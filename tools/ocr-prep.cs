using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;

// Preprocessing that makes small UI text readable for the Windows OCR engine.
//
// Measured on real 10pt Chinese UI captures (white background, black text):
//   raw            -> "不匹谁的是", "程李", "数绢成"   (unusable)
//   2x bicubic     -> "以下叙述不正确的是", "源程序", "函数"  (clean)
//   2x + 1.3 contr -> drops glyphs, turns "B)" into "8)"  (worse)
//   3x             -> strokes merge                     (worse)
// Subpixel (ClearType) fringing also confuses the engine, so pixels are
// reduced to a single luminance channel and optionally hard-thresholded.
public static class OcrPrep
{
    public static Bitmap Improve(Bitmap src, double scale)
    {
        return Improve(src, scale, 1.0, false);
    }

    public static Bitmap Improve(Bitmap src, double scale, double contrast)
    {
        return Improve(src, scale, contrast, false);
    }

    // binarize: snap to pure black/white, which removes anti-aliasing haze.
    public static Bitmap Improve(Bitmap src, double scale, double contrast, bool binarize)
    {
        int w = Math.Max(1, (int)(src.Width * scale));
        int h = Math.Max(1, (int)(src.Height * scale));
        Bitmap dst = new Bitmap(w, h, PixelFormat.Format24bppRgb);

        using (Graphics g = Graphics.FromImage(dst))
        {
            g.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.HighQualityBicubic;
            g.PixelOffsetMode = System.Drawing.Drawing2D.PixelOffsetMode.HighQuality;
            g.DrawImage(src, 0, 0, w, h);
        }

        Rectangle rect = new Rectangle(0, 0, w, h);
        BitmapData bd = dst.LockBits(rect, ImageLockMode.ReadWrite, PixelFormat.Format24bppRgb);
        int stride = bd.Stride;
        byte[] data = new byte[stride * h];
        Marshal.Copy(bd.Scan0, data, 0, data.Length);

        long sum = 0;
        for (int y = 0; y < h; y++)
        {
            int row = y * stride;
            for (int x = 0; x < w; x++)
            {
                int i = row + x * 3;
                sum += (data[i] * 114 + data[i + 1] * 587 + data[i + 2] * 299) / 1000;
            }
        }

        double avg = (double)sum / ((long)w * h);
        bool invert = avg < 128;   // dark theme becomes light paper

        for (int y = 0; y < h; y++)
        {
            int row = y * stride;
            for (int x = 0; x < w; x++)
            {
                int i = row + x * 3;
                double lum = (data[i] * 114 + data[i + 1] * 587 + data[i + 2] * 299) / 1000.0;
                double v = invert ? 255.0 - lum : lum;
                v = (v - 128.0) * contrast + 128.0;
                if (binarize)
                {
                    v = v < 150.0 ? 0.0 : 255.0;
                }
                if (v < 0) v = 0;
                if (v > 255) v = 255;
                byte b = (byte)v;
                data[i] = b;
                data[i + 1] = b;
                data[i + 2] = b;
            }
        }

        Marshal.Copy(data, 0, bd.Scan0, data.Length);
        dst.UnlockBits(bd);
        return dst;
    }
}
