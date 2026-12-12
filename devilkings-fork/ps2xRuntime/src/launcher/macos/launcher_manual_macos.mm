// LOCAL PATCH (macOS Metal): Native PDFKit manual renderer (replaces Windows.Data.Pdf in launcher_manual.cpp).
// Draws each PDF page into `folder/page_NNN.png`, splitting two-page spreads (width > height * 1.15) into left/right halves.
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <PDFKit/PDFKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include "../launcher_manual.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <string>

namespace fs = std::filesystem;

namespace launcher::manual
{
    namespace
    {
        std::string pageName(uint32_t index)
        {
            char name[32];
            std::snprintf(name, sizeof(name), "page_%03u.png", index + 1u);
            return name;
        }

        bool renderPageRectToPng(PDFPage *page, CGRect srcRect, uint32_t targetHeight, const fs::path &outPath)
        {
            const CGFloat aspect = srcRect.size.height > 0.0 ? (srcRect.size.width / srcRect.size.height) : 0.75;
            const size_t outH = std::max<size_t>(16u, targetHeight);
            const size_t outW = std::max<size_t>(16u, static_cast<size_t>(std::lround(outH * aspect)));
            const CGFloat scale = static_cast<CGFloat>(outH) / std::max<CGFloat>(1.0, srcRect.size.height);

            CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
            CGContextRef ctx = CGBitmapContextCreate(
                nullptr, outW, outH, 8, outW * 4u, cs,
                static_cast<uint32_t>(kCGImageAlphaPremultipliedLast) | static_cast<uint32_t>(kCGBitmapByteOrder32Big));
            CGColorSpaceRelease(cs);
            if (!ctx)
                return false;

            // White paper background
            CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 1.0);
            CGContextFillRect(ctx, CGRectMake(0, 0, outW, outH));

            CGContextSaveGState(ctx);
            CGContextScaleCTM(ctx, scale, scale);
            CGContextTranslateCTM(ctx, -srcRect.origin.x, -srcRect.origin.y);
            [page drawWithBox:kPDFDisplayBoxMediaBox toContext:ctx];
            CGContextRestoreGState(ctx);

            CGImageRef cgImg = CGBitmapContextCreateImage(ctx);
            CGContextRelease(ctx);
            if (!cgImg)
                return false;

            NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:outPath.string().c_str()]];
            CGImageDestinationRef dest = CGImageDestinationCreateWithURL(
                (__bridge CFURLRef)url, (__bridge CFStringRef)UTTypePNG.identifier, 1, nullptr);
            bool ok = false;
            if (dest)
            {
                CGImageDestinationAddImage(dest, cgImg, nullptr);
                ok = CGImageDestinationFinalize(dest);
                CFRelease(dest);
            }
            CGImageRelease(cgImg);
            return ok;
        }
    }

    uint32_t cachedPages(const fs::path &folder)
    {
        std::error_code ec;
        uint32_t count = 0u;
        while (fs::exists(folder / pageName(count), ec))
            ++count;
        return count;
    }

    std::string render(const fs::path &pdf, const fs::path &folder, uint32_t height,
                       const std::function<void(uint32_t, uint32_t)> &progress)
    {
        @autoreleasepool
        {
            std::error_code ec;
            fs::create_directories(folder, ec);
            for (uint32_t index = 0u; fs::exists(folder / pageName(index), ec); ++index)
                fs::remove(folder / pageName(index), ec);

            NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:fs::absolute(pdf).string().c_str()]];
            PDFDocument *doc = [[PDFDocument alloc] initWithURL:url];
            if (!doc)
                return "The manual PDF could not be opened.";

            const uint32_t count = static_cast<uint32_t>(doc.pageCount);
            if (count == 0u)
                return "That PDF has no pages.";

            uint32_t written = 0u;
            for (uint32_t i = 0u; i < count; ++i)
            {
                PDFPage *page = [doc pageAtIndex:i];
                if (!page)
                    continue;
                const CGRect box = [page boundsForBox:kPDFDisplayBoxMediaBox];
                if (box.size.width > box.size.height * 1.15)
                {
                    const CGRect left = CGRectMake(box.origin.x, box.origin.y, box.size.width * 0.5, box.size.height);
                    const CGRect right = CGRectMake(box.origin.x + box.size.width * 0.5, box.origin.y,
                                                    box.size.width * 0.5, box.size.height);
                    if (!renderPageRectToPng(page, left, height, folder / pageName(written++)))
                        return "Failed to render left manual page.";
                    if (!renderPageRectToPng(page, right, height, folder / pageName(written++)))
                        return "Failed to render right manual page.";
                }
                else
                {
                    if (!renderPageRectToPng(page, box, height, folder / pageName(written++)))
                        return "Failed to render manual page.";
                }
                if (progress)
                    progress(i + 1u, count);
            }
            return std::string();
        }
    }
}
