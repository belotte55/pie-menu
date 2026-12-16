import Foundation
let cases = try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))) as! [[String: Any]]
for c in cases {
  let raw = (c["angles"] as! [Any]).map { ($0 as? NSNumber)?.doubleValue }
  let out = computeItemAngles(fixFixedAngles(raw), parentAngle: (c["parent"] as? NSNumber)?.doubleValue)
  print(out.map { String(format: "%.4f", $0) }.joined(separator: " "))
}
