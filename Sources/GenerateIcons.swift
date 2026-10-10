import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
func image(_ pixels: Int) -> CGImage {
    let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: CGFloat(pixels)/1024, y: CGFloat(pixels)/1024)
    let tile = CGRect(x: 84, y: 84, width: 856, height: 856)
    let shape = CGPath(roundedRect: tile, cornerWidth: 188, cornerHeight: 188, transform: nil)
    ctx.saveGState(); ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 32, color: CGColor(gray: 0, alpha: 0.22));ctx.setFillColor(CGColor(red: 0.10, green: 0.38, blue: 0.92, alpha: 1));ctx.addPath(shape);ctx.fillPath();ctx.restoreGState()
    ctx.saveGState();ctx.addPath(shape);ctx.clip()
    let colors = [CGColor(red: 0.10, green: 0.32, blue: 0.89, alpha: 1),CGColor(red: 0.02, green: 0.71, blue: 0.72, alpha: 1)] as CFArray
    let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0,1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x:180,y:140), end: CGPoint(x:850,y:940), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.restoreGState()
    ctx.setStrokeColor(CGColor(gray:1,alpha:1));ctx.setLineWidth(48);ctx.setLineCap(.round);ctx.setLineJoin(.round)
    let route = CGMutablePath();route.move(to:CGPoint(x:330,y:512));route.addLine(to:CGPoint(x:452,y:512));route.addCurve(to:CGPoint(x:662,y:700),control1:CGPoint(x:560,y:512),control2:CGPoint(x:554,y:700));ctx.addPath(route);ctx.strokePath()
    let lower = CGMutablePath();lower.move(to:CGPoint(x:452,y:512));lower.addCurve(to:CGPoint(x:662,y:324),control1:CGPoint(x:560,y:512),control2:CGPoint(x:554,y:324));ctx.addPath(lower);ctx.strokePath()
    for point in [CGPoint(x:315,y:512),CGPoint(x:690,y:700),CGPoint(x:690,y:324)] {
        ctx.setFillColor(CGColor(gray:1,alpha:1));ctx.fillEllipse(in:CGRect(x:point.x-57,y:point.y-57,width:114,height:114))
    }
    return ctx.makeImage()!
}
func writePNG(_ img: CGImage, _ url: URL) {
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest,img,nil);precondition(CGImageDestinationFinalize(dest))
}
let iconset = root.appendingPathComponent("AppIcon.iconset",isDirectory:true)
try FileManager.default.createDirectory(at:iconset,withIntermediateDirectories:true)
for n in [16,32,128,256,512] {
    writePNG(image(n),iconset.appendingPathComponent("icon_\(n)x\(n).png"))
    writePNG(image(n*2),iconset.appendingPathComponent("icon_\(n)x\(n)@2x.png"))
}
writePNG(image(1024),root.appendingPathComponent("AppIcon.png"))
print("Generated routing icon set")
