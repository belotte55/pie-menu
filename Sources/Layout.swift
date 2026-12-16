import Foundation

// Line-by-line port of Kando's src/common/math/index.ts (fixFixedAngles, computeItemAngles).
// Angles are in degrees, 0 = up, clockwise. Checked against the TypeScript originals by
// tests/angles.sh.

func largerThan(_ angle: Double, _ than: Double) -> Double {
  angle + (((than - angle) / 360).rounded(.up)) * 360
}

func fixFixedAngles(_ input: [Double?]) -> [Double?] {
  var a = input
  var first: Double?
  var last: Double?
  for i in a.indices {
    guard let v = a[i] else { continue }
    a[i] = largerThan(v, last ?? 0)
    if last == nil { first = a[i] }
    last = a[i]
  }
  guard let first else { return a }

  var lastIndex = -1
  for i in a.indices {
    guard let v = a[i] else { continue }
    if lastIndex >= 0 && v == a[lastIndex] { a[i] = nil } else { lastIndex = i }
  }
  for i in a.indices { if let v = a[i], v >= first + 360 { a[i] = nil } }
  return a
}

func computeItemAngles(_ itemAngles: [Double?], parentAngle: Double?) -> [Double] {
  let n = itemAngles.count
  if n == 0 { return [] }
  var out = [Double](repeating: 0, count: n)
  var parent = parentAngle

  var fixed: [(angle: Double, index: Int)] = []
  for (i, a) in itemAngles.enumerated() { if let a, a >= 0 { fixed.append((a, i)) } }

  if let p = parent {
    for i in fixed.indices where abs(fixed[i].angle - p) < 0.0001 { fixed[i].angle += 0.1 }
  }

  var k = 0
  while k < fixed.count - 1 {
    if fixed[k].angle > fixed[k + 1].angle { fixed.remove(at: k + 1) } else { k += 1 }
  }

  if fixed.isEmpty {
    var firstAngle = 0.0
    if let p = parent {
      let wedge = 360 / Double(n + 1)
      var minAngle = 360.0
      for i in 0..<n {
        minAngle = min(minAngle, (p + Double(i + 1) * wedge).truncatingRemainder(dividingBy: 360))
      }
      firstAngle = minAngle
    }
    fixed.append((firstAngle, 0))
    out[0] = firstAngle
  }

  for j in fixed.indices {
    let beginIndex = fixed[j].index
    let beginAngle = fixed[j].angle
    let endIndex = fixed[(j + 1) % fixed.count].index
    var endAngle = fixed[(j + 1) % fixed.count].angle

    out[beginIndex] = beginAngle
    if endAngle <= beginAngle { endAngle += 360 }

    var count = (endIndex - beginIndex - 1 + n) % n
    var parentInWedge = false
    if var p = parent {
      if p < beginAngle { p += 360; parent = p }  // the TS code mutates parentAngle too
      parentInWedge = p > beginAngle && p < endAngle
      if parentInWedge { count += 1 }
    }

    let gap = (endAngle - beginAngle) / Double(count + 1)
    var index = (beginIndex + 1) % n
    var c = 1
    var parentGapRequired = parentInWedge
    while index != endIndex {
      var angle = beginAngle + gap * Double(c)
      if parentGapRequired, angle + gap / 2 - parent! > 0 {
        c += 1
        angle = beginAngle + gap * Double(c)
        parentGapRequired = false
      }
      out[index] = angle.truncatingRemainder(dividingBy: 360)
      index = (index + 1) % n
      c += 1
    }
  }
  return out
}

func angularDifference(_ a: Double, _ b: Double) -> Double {
  let d = abs(a.truncatingRemainder(dividingBy: 360) - b.truncatingRemainder(dividingBy: 360))
  return min(d, 360 - d)
}
