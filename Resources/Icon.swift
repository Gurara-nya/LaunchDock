import AppKit

let dir = URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
func color(_ r:CGFloat,_ g:CGFloat,_ b:CGFloat,_ a:CGFloat=1)->NSColor {
    NSColor(srgbRed:r,green:g,blue:b,alpha:a)
}
for (pt,scale) in [(16,1),(16,2),(32,1),(32,2),(128,1),(128,2),(256,1),(256,2),(512,1),(512,2)] {
    let n=pt*scale
    let rep=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:n,pixelsHigh:n,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current=NSGraphicsContext(bitmapImageRep:rep)
    let c=NSGraphicsContext.current!.cgContext
    c.scaleBy(x:CGFloat(n)/1024,y:CGFloat(n)/1024)
    let tile=NSBezierPath(roundedRect:NSRect(x:84,y:84,width:856,height:856),xRadius:200,yRadius:200)
    c.saveGState()
    c.setShadow(offset:.init(width:0,height:-16), blur:32,color:color(0,0.04,0.19,0.32).cgColor)
    color(0.05,0.27,0.83).setFill();tile.fill()
    c.restoreGState()
    NSGradient(colors:[color(0.14,0.82,0.99),color(0.05,0.46,0.98),color(0.23,0.2,0.84)])!.draw(in:tile,angle:-65)
    color(1,1,1,0.32).setStroke();tile.lineWidth=8;tile.stroke()
    c.setShadow(offset:.init(width:0,height:-10),blur:18,color:color(0,0.08,0.45,0.35).cgColor)
    for (x,y) in [(232,552),(548,552),(232,236)] {
        let s=NSBezierPath(roundedRect:NSRect(x:x,y:y,width:244,height:244),xRadius:70,yRadius:70)
        NSGradient(colors:[color(1,1,1,0.98),color(0.77,0.94,1,0.74)])!.draw(in:s,angle:-90)
        color(1,1,1,0.8).setStroke();s.lineWidth=8;s.stroke()
    }
    let ring=NSBezierPath(ovalIn:NSRect(x:556,y:286,width:200,height:200))
    ring.move(to:.init(x:729,y:313));ring.line(to:.init(x:811,y:231))
    ring.lineWidth=56;ring.lineCapStyle = .round
    NSColor.white.setStroke();ring.stroke()
    NSGraphicsContext.restoreGraphicsState()
    let name="icon_\(pt)x\(pt)" + (scale==2 ? "@2x":"") + ".png"
    try rep.representation(using:.png,properties:[:])!.write(to:dir.appendingPathComponent(name))
}
