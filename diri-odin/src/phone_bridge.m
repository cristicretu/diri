// The pairing code's pixels (phone_settings.odin), drawn by Core Image.
#import <CoreImage/CoreImage.h>
#import <Foundation/Foundation.h>

// One byte per module (1 = dark), row-major, no quiet zone. Returns the side length, 0 on failure.
int32_t diri_os_qr_modules(const uint8_t *text, int32_t len, uint8_t *out, int32_t cap) {
    @autoreleasepool {
        CIFilter *f = [NSClassFromString(@"CIFilter") performSelector:@selector(filterWithName:) withObject:@"CIQRCodeGenerator"];
        if (!f || len <= 0) return 0;
        [f setValue:[NSData dataWithBytes:text length:(NSUInteger)len] forKey:@"inputMessage"];
        [f setValue:@"M" forKey:@"inputCorrectionLevel"];
        CIImage *img = [f valueForKey:@"outputImage"];
        if (!img) return 0;
        int w = (int)img.extent.size.width, h = (int)img.extent.size.height;
        if (w <= 2 || w != h || w > 200) return 0;
        NSMutableData *px = [NSMutableData dataWithLength:(NSUInteger)(w * h)];
        CGColorSpaceRef gray = CGColorSpaceCreateDeviceGray();
        CIContext *cx = [NSClassFromString(@"CIContext") performSelector:@selector(contextWithOptions:) withObject:nil];
        CGImageRef cg = [cx createCGImage:img fromRect:img.extent];
        CGContextRef bc = CGBitmapContextCreate(px.mutableBytes, (size_t)w, (size_t)h, 8, (size_t)w, gray, (CGBitmapInfo)kCGImageAlphaNone);
        if (bc && cg) CGContextDrawImage(bc, CGRectMake(0, 0, w, h), cg);
        if (bc) CGContextRelease(bc);
        if (cg) CGImageRelease(cg);
        CGColorSpaceRelease(gray);
        // Trim Core Image's one-module margin: the view draws its own quiet zone.
        const uint8_t *p = px.bytes;
        int x0 = w, y0 = h, x1 = -1, y1 = -1;
        for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) if (p[y * w + x] < 128) {
            if (x < x0) x0 = x;
            if (x > x1) x1 = x;
            if (y < y0) y0 = y;
            if (y > y1) y1 = y;
        }
        int side = x1 - x0 + 1;
        if (side < 21 || side != y1 - y0 + 1 || side * side > cap) return 0;
        for (int y = 0; y < side; y++) for (int x = 0; x < side; x++) out[y * side + x] = p[(y0 + y) * w + x0 + x] < 128 ? 1 : 0;
        return side;
    }
}
