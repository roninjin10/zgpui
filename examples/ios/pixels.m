// Check a screenshot of the temporary simulator. Convert to sRGB before
// testing for the app's colors. Ignore system bars and rounded corners.
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <CoreGraphics/CoreGraphics.h>

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 2) return 2;
        NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]]];
        CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
        if (!source) return 3;
        CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
        CFRelease(source);
        if (!image) return 4;
        size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image);
        if (w < 200 || h < 300 || w > 8192 || h > 8192) return 5;
        CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, 4 * w, space,
            kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(space);
        if (!ctx) return 6;
        CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), image);
        CGImageRelease(image);
        uint8_t *pixels = CGBitmapContextGetData(ctx);
        size_t dark = 0, blue = 0, white = 0, count = 0;
        for (size_t y = h / 5; y < 4 * h / 5; y++) {
            for (size_t x = w / 8; x < 7 * w / 8; x++) {
                uint8_t *p = pixels + 4 * (x + y * w);
                int r = p[0], g = p[1], b = p[2];
                dark += abs(r - 16) <= 10 && abs(g - 22) <= 10 && abs(b - 34) <= 10;
                blue += abs(r - 36) <= 20 && abs(g - 107) <= 20 && abs(b - 253) <= 20;
                white += r >= 205 && g >= 205 && b >= 205;
                count++;
            }
        }
        CGContextRelease(ctx);
        printf("Display %zux%zu, background %zu, button %zu, foreground %zu of %zu pixels\n",
               w, h, dark, blue, white, count);
        return dark > count / 2 && blue > count / 200 && white > count / 1000 ? 0 : 1;
    }
}
