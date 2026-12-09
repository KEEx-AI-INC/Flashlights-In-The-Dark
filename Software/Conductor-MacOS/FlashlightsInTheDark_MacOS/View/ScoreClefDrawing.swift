import SwiftUI

/// Engraving outlines from Bravura 1.45 (SIL OFL; see ScoreClefs-OFL.txt).
/// Coordinates are staff spaces, with y=0 on the defining G/F staff line.
/// Extracted from SMuFL E050/E062 at 4 pt: one em equals four staff spaces.
/// Keep these vector outlines independent of the fonts installed on the Mac.
enum ScoreClefDrawing {
  static func draw(context: inout GraphicsContext, vertical: ScoreVerticalLayout) {
    let space = vertical.staffSpace
    for (glyph, bottom, lineFromBottom) in [
      (treble, vertical.trebleBottom, 1.0),
      (bass, vertical.bassBottom, 3.0)
    ] {
      // Extend each staff beneath its clef, joining the scrolling staff at the gutter.
      var staff = Path()
      for index in 0..<5 {
        let y = bottom - Double(index) * space
        staff.move(to: CGPoint(x: 8, y: y))
        staff.addLine(to: CGPoint(x: vertical.clefGutter, y: y))
      }
      context.stroke(staff, with: .color(.white.opacity(0.4)), lineWidth: 1)
      let bounds = glyph.boundingRect
      let originX = (vertical.clefGutter - bounds.width * space) / 2 - bounds.minX * space
      let anchorY = bottom - lineFromBottom * space
      let transform = CGAffineTransform(a: space, b: 0, c: 0, d: -space,
                                       tx: originX, ty: anchorY)
      context.fill(glyph.applying(transform), with: .color(.white))
    }
  }
  static let treble: Path = {
    var p = Path()
    p.move(to: CGPoint(x: 1.444, y: 1.048))
    p.addCurve(to: CGPoint(x: 1.384, y: 0.952), control1: CGPoint(x: 1.456, y: 0.972), control2: CGPoint(x: 1.456, y: 0.976))
    p.addCurve(to: CGPoint(x: 0.804, y: 0.176), control1: CGPoint(x: 1.032, y: 0.832), control2: CGPoint(x: 0.804, y: 0.516))
    p.addCurve(to: CGPoint(x: 1.264, y: -0.532), control1: CGPoint(x: 0.804, y: -0.184), control2: CGPoint(x: 0.992, y: -0.44))
    p.addCurve(to: CGPoint(x: 1.372, y: -0.556), control1: CGPoint(x: 1.296, y: -0.544), control2: CGPoint(x: 1.344, y: -0.556))
    p.addCurve(to: CGPoint(x: 1.42, y: -0.512), control1: CGPoint(x: 1.404, y: -0.556), control2: CGPoint(x: 1.42, y: -0.536))
    p.addCurve(to: CGPoint(x: 1.36, y: -0.46), control1: CGPoint(x: 1.42, y: -0.484), control2: CGPoint(x: 1.388, y: -0.472))
    p.addCurve(to: CGPoint(x: 1.072, y: -0.032), control1: CGPoint(x: 1.192, y: -0.388), control2: CGPoint(x: 1.072, y: -0.216))
    p.addCurve(to: CGPoint(x: 1.472, y: 0.436), control1: CGPoint(x: 1.072, y: 0.196), control2: CGPoint(x: 1.228, y: 0.368))
    p.addCurve(to: CGPoint(x: 1.552, y: 0.404), control1: CGPoint(x: 1.536, y: 0.452), control2: CGPoint(x: 1.544, y: 0.448))
    p.addLine(to: CGPoint(x: 1.752, y: -0.788))
    p.addCurve(to: CGPoint(x: 1.696, y: -0.844), control1: CGPoint(x: 1.76, y: -0.832), control2: CGPoint(x: 1.756, y: -0.832))
    p.addCurve(to: CGPoint(x: 1.472, y: -0.864), control1: CGPoint(x: 1.632, y: -0.856), control2: CGPoint(x: 1.552, y: -0.864))
    p.addCurve(to: CGPoint(x: 0.32, y: 0.08), control1: CGPoint(x: 0.772, y: -0.864), control2: CGPoint(x: 0.32, y: -0.476))
    p.addCurve(to: CGPoint(x: 0.692, y: 1.008), control1: CGPoint(x: 0.32, y: 0.316), control2: CGPoint(x: 0.36, y: 0.632))
    p.addCurve(to: CGPoint(x: 1.304, y: 1.576), control1: CGPoint(x: 0.932, y: 1.276), control2: CGPoint(x: 1.116, y: 1.424))
    p.addCurve(to: CGPoint(x: 1.36, y: 1.56), control1: CGPoint(x: 1.344, y: 1.608), control2: CGPoint(x: 1.352, y: 1.604))
    p.closeSubpath()
    p.move(to: CGPoint(x: 1.88, y: 3.772))
    p.addCurve(to: CGPoint(x: 2.12, y: 3.444), control1: CGPoint(x: 2.012, y: 3.772), control2: CGPoint(x: 2.12, y: 3.664))
    p.addCurve(to: CGPoint(x: 1.424, y: 2.364), control1: CGPoint(x: 2.12, y: 3.0), control2: CGPoint(x: 1.74, y: 2.64))
    p.addCurve(to: CGPoint(x: 1.372, y: 2.396), control1: CGPoint(x: 1.396, y: 2.34), control2: CGPoint(x: 1.38, y: 2.344))
    p.addCurve(to: CGPoint(x: 1.348, y: 2.764), control1: CGPoint(x: 1.356, y: 2.5), control2: CGPoint(x: 1.348, y: 2.636))
    p.addCurve(to: CGPoint(x: 1.88, y: 3.772), control1: CGPoint(x: 1.348, y: 3.388), control2: CGPoint(x: 1.636, y: 3.772))
    p.closeSubpath()
    p.move(to: CGPoint(x: 1.72, y: 0.412))
    p.addCurve(to: CGPoint(x: 1.764, y: 0.468), control1: CGPoint(x: 1.712, y: 0.46), control2: CGPoint(x: 1.716, y: 0.472))
    p.addCurve(to: CGPoint(x: 2.356, y: -0.184), control1: CGPoint(x: 2.088, y: 0.44), control2: CGPoint(x: 2.356, y: 0.168))
    p.addCurve(to: CGPoint(x: 1.98, y: -0.752), control1: CGPoint(x: 2.356, y: -0.436), control2: CGPoint(x: 2.204, y: -0.64))
    p.addCurve(to: CGPoint(x: 1.916, y: -0.728), control1: CGPoint(x: 1.932, y: -0.776), control2: CGPoint(x: 1.924, y: -0.776))
    p.closeSubpath()
    p.move(to: CGPoint(x: 1.504, y: 1.66))
    p.addCurve(to: CGPoint(x: 1.528, y: 1.736), control1: CGPoint(x: 1.496, y: 1.708), control2: CGPoint(x: 1.504, y: 1.712))
    p.addCurve(to: CGPoint(x: 2.288, y: 3.26), control1: CGPoint(x: 1.96, y: 2.14), control2: CGPoint(x: 2.288, y: 2.648))
    p.addCurve(to: CGPoint(x: 2.028, y: 4.192), control1: CGPoint(x: 2.288, y: 3.608), control2: CGPoint(x: 2.192, y: 3.952))
    p.addCurve(to: CGPoint(x: 1.82, y: 4.392), control1: CGPoint(x: 1.968, y: 4.28), control2: CGPoint(x: 1.864, y: 4.392))
    p.addCurve(to: CGPoint(x: 1.56, y: 4.2), control1: CGPoint(x: 1.764, y: 4.392), control2: CGPoint(x: 1.64, y: 4.288))
    p.addCurve(to: CGPoint(x: 1.168, y: 2.956), control1: CGPoint(x: 1.264, y: 3.872), control2: CGPoint(x: 1.168, y: 3.372))
    p.addCurve(to: CGPoint(x: 1.224, y: 2.3), control1: CGPoint(x: 1.168, y: 2.724), control2: CGPoint(x: 1.196, y: 2.464))
    p.addCurve(to: CGPoint(x: 1.188, y: 2.204), control1: CGPoint(x: 1.232, y: 2.252), control2: CGPoint(x: 1.236, y: 2.244))
    p.addCurve(to: CGPoint(x: 0.0, y: 0.348), control1: CGPoint(x: 0.612, y: 1.728), control2: CGPoint(x: 0.0, y: 1.156))
    p.addCurve(to: CGPoint(x: 1.456, y: -1.008), control1: CGPoint(x: 0.0, y: -0.348), control2: CGPoint(x: 0.476, y: -1.008))
    p.addCurve(to: CGPoint(x: 1.732, y: -0.984), control1: CGPoint(x: 1.548, y: -1.008), control2: CGPoint(x: 1.652, y: -1.0))
    p.addCurve(to: CGPoint(x: 1.792, y: -1.02), control1: CGPoint(x: 1.776, y: -0.976), control2: CGPoint(x: 1.784, y: -0.972))
    p.addCurve(to: CGPoint(x: 1.9, y: -1.824), control1: CGPoint(x: 1.84, y: -1.288), control2: CGPoint(x: 1.9, y: -1.636))
    p.addCurve(to: CGPoint(x: 1.264, y: -2.488), control1: CGPoint(x: 1.9, y: -2.416), control2: CGPoint(x: 1.5, y: -2.488))
    p.addCurve(to: CGPoint(x: 0.944, y: -2.372), control1: CGPoint(x: 1.048, y: -2.488), control2: CGPoint(x: 0.944, y: -2.424))
    p.addCurve(to: CGPoint(x: 1.072, y: -2.304), control1: CGPoint(x: 0.944, y: -2.344), control2: CGPoint(x: 0.98, y: -2.332))
    p.addCurve(to: CGPoint(x: 1.34, y: -1.928), control1: CGPoint(x: 1.196, y: -2.268), control2: CGPoint(x: 1.34, y: -2.16))
    p.addCurve(to: CGPoint(x: 0.956, y: -1.52), control1: CGPoint(x: 1.34, y: -1.708), control2: CGPoint(x: 1.2, y: -1.52))
    p.addCurve(to: CGPoint(x: 0.528, y: -1.98), control1: CGPoint(x: 0.688, y: -1.52), control2: CGPoint(x: 0.528, y: -1.732))
    p.addCurve(to: CGPoint(x: 1.288, y: -2.632), control1: CGPoint(x: 0.528, y: -2.24), control2: CGPoint(x: 0.684, y: -2.632))
    p.addCurve(to: CGPoint(x: 2.076, y: -1.832), control1: CGPoint(x: 1.556, y: -2.632), control2: CGPoint(x: 2.076, y: -2.512))
    p.addCurve(to: CGPoint(x: 1.96, y: -0.976), control1: CGPoint(x: 2.076, y: -1.604), control2: CGPoint(x: 2.004, y: -1.224))
    p.addCurve(to: CGPoint(x: 2.012, y: -0.908), control1: CGPoint(x: 1.952, y: -0.928), control2: CGPoint(x: 1.956, y: -0.932))
    p.addCurve(to: CGPoint(x: 2.684, y: 0.044), control1: CGPoint(x: 2.416, y: -0.748), control2: CGPoint(x: 2.684, y: -0.408))
    p.addCurve(to: CGPoint(x: 1.72, y: 1.008), control1: CGPoint(x: 2.684, y: 0.556), control2: CGPoint(x: 2.308, y: 1.008))
    p.addCurve(to: CGPoint(x: 1.604, y: 1.08), control1: CGPoint(x: 1.616, y: 1.008), control2: CGPoint(x: 1.616, y: 1.008))
    p.closeSubpath()
    return p
  }()
  static let bass: Path = {
    var p = Path()
    p.move(to: CGPoint(x: 1.008, y: 1.048))
    p.addCurve(to: CGPoint(x: 0.0, y: 0.156), control1: CGPoint(x: 0.312, y: 1.048), control2: CGPoint(x: 0.0, y: 0.54))
    p.addCurve(to: CGPoint(x: 0.492, y: -0.44), control1: CGPoint(x: 0.0, y: -0.164), control2: CGPoint(x: 0.168, y: -0.44))
    p.addCurve(to: CGPoint(x: 0.916, y: -0.016), control1: CGPoint(x: 0.744, y: -0.44), control2: CGPoint(x: 0.916, y: -0.264))
    p.addCurve(to: CGPoint(x: 0.532, y: 0.4), control1: CGPoint(x: 0.916, y: 0.24), control2: CGPoint(x: 0.728, y: 0.4))
    p.addCurve(to: CGPoint(x: 0.332, y: 0.372), control1: CGPoint(x: 0.424, y: 0.4), control2: CGPoint(x: 0.384, y: 0.372))
    p.addCurve(to: CGPoint(x: 0.268, y: 0.444), control1: CGPoint(x: 0.28, y: 0.372), control2: CGPoint(x: 0.268, y: 0.404))
    p.addCurve(to: CGPoint(x: 0.916, y: 0.896), control1: CGPoint(x: 0.268, y: 0.604), control2: CGPoint(x: 0.508, y: 0.896))
    p.addCurve(to: CGPoint(x: 1.524, y: -0.148), control1: CGPoint(x: 1.34, y: 0.896), control2: CGPoint(x: 1.524, y: 0.48))
    p.addCurve(to: CGPoint(x: 0.04, y: -2.42), control1: CGPoint(x: 1.524, y: -1.264), control2: CGPoint(x: 0.972, y: -1.888))
    p.addCurve(to: CGPoint(x: -0.02, y: -2.492), control1: CGPoint(x: 0.004, y: -2.44), control2: CGPoint(x: -0.02, y: -2.46))
    p.addCurve(to: CGPoint(x: 0.032, y: -2.54), control1: CGPoint(x: -0.02, y: -2.516), control2: CGPoint(x: -0.004, y: -2.54))
    p.addCurve(to: CGPoint(x: 0.1, y: -2.52), control1: CGPoint(x: 0.052, y: -2.54), control2: CGPoint(x: 0.076, y: -2.532))
    p.addCurve(to: CGPoint(x: 2.124, y: -0.112), control1: CGPoint(x: 1.084, y: -2.04), control2: CGPoint(x: 2.124, y: -1.328))
    p.addCurve(to: CGPoint(x: 1.008, y: 1.048), control1: CGPoint(x: 2.124, y: 0.584), control2: CGPoint(x: 1.7, y: 1.048))
    p.closeSubpath()
    p.move(to: CGPoint(x: 2.52, y: -0.284))
    p.addCurve(to: CGPoint(x: 2.304, y: -0.5), control1: CGPoint(x: 2.396, y: -0.284), control2: CGPoint(x: 2.304, y: -0.376))
    p.addCurve(to: CGPoint(x: 2.52, y: -0.716), control1: CGPoint(x: 2.304, y: -0.624), control2: CGPoint(x: 2.396, y: -0.716))
    p.addCurve(to: CGPoint(x: 2.736, y: -0.5), control1: CGPoint(x: 2.644, y: -0.716), control2: CGPoint(x: 2.736, y: -0.624))
    p.addCurve(to: CGPoint(x: 2.52, y: -0.284), control1: CGPoint(x: 2.736, y: -0.376), control2: CGPoint(x: 2.644, y: -0.284))
    p.closeSubpath()
    p.move(to: CGPoint(x: 2.516, y: 0.72))
    p.addCurve(to: CGPoint(x: 2.296, y: 0.5), control1: CGPoint(x: 2.392, y: 0.72), control2: CGPoint(x: 2.296, y: 0.624))
    p.addCurve(to: CGPoint(x: 2.516, y: 0.28), control1: CGPoint(x: 2.296, y: 0.376), control2: CGPoint(x: 2.392, y: 0.28))
    p.addCurve(to: CGPoint(x: 2.736, y: 0.5), control1: CGPoint(x: 2.64, y: 0.28), control2: CGPoint(x: 2.736, y: 0.376))
    p.addCurve(to: CGPoint(x: 2.516, y: 0.72), control1: CGPoint(x: 2.736, y: 0.624), control2: CGPoint(x: 2.64, y: 0.72))
    p.closeSubpath()
    return p
  }()

}
