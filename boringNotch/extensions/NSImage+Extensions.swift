//
//  Image2Color.swift
//  boringNotch
//
//  Created by Richard Kunkli on 07/08/2024.
//

import SwiftUI
import AppKit
import Cocoa
import Foundation
import CoreImage
import CoreGraphics
import CoreImage.CIFilterBuiltins

extension NSImage {

    
    func averageColor(completion: @escaping (NSColor?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            guard let cgImage = self.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                DispatchQueue.main.async {
                    completion(nil)
                }
                return
            }
            
            let width = cgImage.width
            let height = cgImage.height
            let totalPixels = width * height
            
            guard let context = CGContext(data: nil,
                                          width: width,
                                          height: height,
                                          bitsPerComponent: 8,
                                          bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                DispatchQueue.main.async {
                    completion(nil)
                }
                return
            }
            
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            
            guard let data = context.data else {
                DispatchQueue.main.async {
                    completion(nil)
                }
                return
            }
            
            let pointer = data.bindMemory(to: UInt32.self, capacity: totalPixels)
            
            var totalRed: UInt64 = 0
            var totalGreen: UInt64 = 0
            var totalBlue: UInt64 = 0
            
            for i in 0..<totalPixels {
                let color = pointer[i]
                totalRed += UInt64(color & 0xFF)
                totalGreen += UInt64((color >> 8) & 0xFF)
                totalBlue += UInt64((color >> 16) & 0xFF)
            }
            
            let averageRed = CGFloat(totalRed) / CGFloat(totalPixels) / 255.0
            let averageGreen = CGFloat(totalGreen) / CGFloat(totalPixels) / 255.0
            let averageBlue = CGFloat(totalBlue) / CGFloat(totalPixels) / 255.0
            
            let minBrightness: CGFloat = 0.5
            let isNearBlack = averageRed < 0.03 && averageGreen < 0.03 && averageBlue < 0.03
            
            var finalColor: NSColor
            
            if isNearBlack {
                // If it's near black, just return a gray color with the minimum brightness
                finalColor = NSColor(white: minBrightness, alpha: 1.0)
            } else {
                var color = NSColor(red: averageRed, green: averageGreen, blue: averageBlue, alpha: 1.0)
                
                var hue: CGFloat = 0
                var saturation: CGFloat = 0
                var brightness: CGFloat = 0
                var alpha: CGFloat = 0
                
                color.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
                
                if brightness < minBrightness {
                    // Increase brightness while maintaining hue and reducing saturation
                    let saturationScale = brightness / minBrightness
                    color = NSColor(hue: hue,
                                    saturation: saturation * saturationScale,
                                    brightness: minBrightness,
                                    alpha: alpha)
                }
                
                finalColor = color
            }
            
            DispatchQueue.main.async {
                completion(finalColor)
            }
        }
        
    }
    
    func getBrightness() -> CGFloat {
        guard let cgImage = self.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return 0
        }
        
        let inputImage = CIImage(cgImage: cgImage)
        
        let filter = CIFilter.areaAverage()
        filter.inputImage = inputImage
        filter.extent = inputImage.extent
        
        guard let outputImage = filter.outputImage else {
            return 0
        }
        
        let context = CIContext(options: nil)
        
        var bitmap = [UInt8](repeating: 0, count: 4)
        context.render(outputImage,
                       toBitmap: &bitmap,
                       rowBytes: 4,
                       bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBA8,
                       colorSpace: CGColorSpaceCreateDeviceRGB())
        
        let brightness = (0.2126 * CGFloat(bitmap[0]) + 0.7152 * CGFloat(bitmap[1]) + 0.0722 * CGFloat(bitmap[2])) / 255.0
        
        return brightness
    }
}

extension Color {
    func ensureMinimumBrightness(factor: CGFloat) -> Color {
        guard factor >= 0 && factor <= 1 else {
            return self // Return original color if factor is out of bounds
        }
        
        let nsColor = NSColor(self)
        
        // Convert to RGB color space
        guard let rgbColor = nsColor.usingColorSpace(.sRGB) else {
            return self // Return original color if conversion fails
        }
        
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        
        rgbColor.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        
        // Calculate perceived brightness using the formula: (0.299*R + 0.587*G + 0.114*B)
        let perceivedBrightness = (0.2126 * red + 0.7152 * green + 0.0722 * blue)
        
        let scale = factor / perceivedBrightness
        red = min(red * scale, 1.0)
        green = min(green * scale, 1.0)
        blue = min(blue * scale, 1.0)
        
        return Color(red: Double(red), green: Double(green), blue: Double(blue), opacity: Double(alpha))
    }
}

extension NSImage {
    /// Up to `count` vivid colours from the image, most present first: pixels are
    /// grouped by hue, and each group's colour is pushed bright enough to glow.
    /// Empty for a greyscale image.
    func vividPalette(count: Int = 3) -> [NSColor] {
        let side = 24
        guard let cgImage = cgImage(forProposedRect: nil, context: nil, hints: nil),
              let context = CGContext(
                data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return [] }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let data = context.data else { return [] }
        let pixels = data.bindMemory(to: UInt8.self, capacity: side * side * 4)

        var bins = [(weight: CGFloat, red: CGFloat, green: CGFloat, blue: CGFloat)](repeating: (0, 0, 0, 0), count: 12)
        for index in 0..<side * side {
            let red = CGFloat(pixels[index * 4]) / 255, green = CGFloat(pixels[index * 4 + 1]) / 255, blue = CGFloat(pixels[index * 4 + 2]) / 255
            let high = max(red, green, blue), low = min(red, green, blue)
            let saturation = high == 0 ? 0 : (high - low) / high
            guard saturation > 0.25, high > 0.2 else { continue }
            // Bins are centred on the primaries, so reds on either side of the hue wrap land together.
            let bin = Int(NSColor(red: red, green: green, blue: blue, alpha: 1).hueComponent * 12 + 0.5) % 12
            let weight = saturation * high
            bins[bin] = (bins[bin].weight + weight, bins[bin].red + red * weight, bins[bin].green + green * weight, bins[bin].blue + blue * weight)
        }
        let ranked = bins.filter { $0.weight > 0 }.sorted { $0.weight > $1.weight }
        // A few stray pixels are not a colour of the cover.
        let floor = (ranked.first?.weight ?? 0) * 0.15
        return ranked.filter { $0.weight >= floor }.prefix(count).map { bin in
            let mean = NSColor(red: bin.red / bin.weight, green: bin.green / bin.weight, blue: bin.blue / bin.weight, alpha: 1)
            return NSColor(hue: mean.hueComponent, saturation: max(mean.saturationComponent, 0.6), brightness: max(mean.brightnessComponent, 0.9), alpha: 1)
        }
    }

    #if DEBUG
    static func paletteSelfCheck() {
        // Built from explicit sRGB pixels, so the result doesn't depend on the display's colour profile.
        func swatch(_ left: CGColor, _ right: CGColor?) -> NSImage {
            let context = CGContext(
                data: nil, width: 20, height: 20, bitsPerComponent: 8, bytesPerRow: 80,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            context.setFillColor(left)
            context.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
            if let right {
                context.setFillColor(right)
                context.fill(CGRect(x: 12, y: 0, width: 8, height: 20))
            }
            return NSImage(cgImage: context.makeImage()!, size: NSSize(width: 20, height: 20))
        }
        let hues = swatch(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1), CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
            .vividPalette().map(\.hueComponent)
        // Red's hue can come back as 0 or as 1: they are the same colour.
        assert(hues.count == 2 && min(hues[0], 1 - hues[0]) < 0.08 && abs(hues[1] - 0.667) < 0.08, "palette: \(hues)")
        assert(swatch(CGColor(gray: 0.5, alpha: 1), nil).vividPalette().isEmpty)
    }
    #endif
}
