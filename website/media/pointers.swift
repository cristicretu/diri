// Writes three pointers (arrow, hand, text) as raw pixels at twice their size, for scenes.odin to draw
// into the clips. The hand is the Mac's own; without a window it has no arrow or text pointer to give,
// so those two are drawn here in the same shapes. Opens no window.
import AppKit
var data = Data()
func put(_ v: Int) { var x = Int32(v).littleEndian; data.append(Data(bytes: &x, count: 4)) }
func sprite(_ w: Int, _ h: Int, _ hx: Int, _ hy: Int, _ draw: () -> Void) {
  let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: w * 4, bitsPerPixel: 32)!
  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
  draw()
  NSGraphicsContext.restoreGraphicsState()
  put(w); put(h); put(hx); put(hy)
  data.append(Data(bytes: rep.bitmapData!, count: w * h * 4))
}
func path(_ points: [(CGFloat, CGFloat)], height: CGFloat, at: CGFloat) -> NSBezierPath {
  let p = NSBezierPath()
  for (i, q) in points.enumerated() { let s = NSPoint(x: at + q.0 * 2, y: height - at - q.1 * 2); if i == 0 { p.move(to: s) } else { p.line(to: s) } }
  p.close(); p.lineJoinStyle = .round
  return p
}
func shadow() { let s = NSShadow(); s.shadowColor = NSColor.black.withAlphaComponent(0.35); s.shadowBlurRadius = 5; s.shadowOffset = NSSize(width: 0, height: -2); s.set() }
sprite(48, 60, 8, 8) {
  let p = path([(0, 0), (0, 16.2), (3.7, 12.8), (6.1, 18.5), (8.7, 17.4), (6.3, 11.8), (11.4, 11.8)], height: 60, at: 8)
  NSGraphicsContext.saveGraphicsState(); shadow(); NSColor.white.set(); p.lineWidth = 5; p.stroke(); NSGraphicsContext.restoreGraphicsState()
  NSColor.black.set(); p.fill()
}
let hand = NSCursor.pointingHand
sprite(Int(hand.image.size.width * 2), Int(hand.image.size.height * 2), Int(hand.hotSpot.x * 2), Int(hand.hotSpot.y * 2)) {
  hand.image.draw(in: NSRect(x: 0, y: 0, width: hand.image.size.width * 2, height: hand.image.size.height * 2))
}
sprite(28, 48, 14, 24) {
  let p = NSBezierPath()
  p.move(to: NSPoint(x: 14, y: 8)); p.line(to: NSPoint(x: 14, y: 40))
  for y in [CGFloat(6), 42] { p.move(to: NSPoint(x: 8, y: y)); p.curve(to: NSPoint(x: 20, y: y), controlPoint1: NSPoint(x: 13, y: y), controlPoint2: NSPoint(x: 15, y: y == 6 ? 10 : 38)) }
  p.lineCapStyle = .round
  NSColor.white.set(); p.lineWidth = 5; p.stroke()
  NSColor.black.set(); p.lineWidth = 2; p.stroke()
}
try! data.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
