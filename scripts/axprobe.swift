import AppKit
import ApplicationServices
let a = CommandLine.arguments
let app = NSRunningApplication.runningApplications(withBundleIdentifier: "local.toolledger.app").first!
let root = AXUIElementCreateApplication(app.processIdentifier)
func get(_ e: AXUIElement, _ k: String) -> AnyObject? { var v: AnyObject?; AXUIElementCopyAttributeValue(e, k as CFString, &v); return v }
func text(_ e: AXUIElement) -> String { ["AXTitle","AXDescription","AXValue","AXHelp"].compactMap { get(e, $0) as? String }.joined(separator: "|") }
func rect(_ e: AXUIElement) -> CGRect {
  var p = CGPoint.zero, s = CGSize.zero
  if let v = get(e, "AXPosition") { AXValueGetValue(v as! AXValue, .cgPoint, &p) }
  if let v = get(e, "AXSize") { AXValueGetValue(v as! AXValue, .cgSize, &s) }
  return CGRect(origin: p, size: s)
}
func walk(_ e: AXUIElement, _ d: Int, _ f: (AXUIElement) -> Bool) -> Bool {
  if f(e) { return true }
  if d > 40 { return false }
  for c in (get(e, "AXChildren") as? [AXUIElement]) ?? [] { if walk(c, d + 1, f) { return true } }
  return false
}
func click(_ p: CGPoint) {
  for t in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] { CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: p, mouseButton: .left)!.post(tap: .cghidEventTap); usleep(80000) }
}
print("trusted", AXIsProcessTrusted())
if a[1] == "scroll" {
  CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: 860, y: 500), mouseButton: .left)!.post(tap: .cghidEventTap)
  for _ in 0..<20 { CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -80, wheel2: 0, wheel3: 0)!.post(tap: .cghidEventTap); usleep(20000) }
  exit(0)
}
var seen: [String] = []
let ok = walk(root, 0) { e in
  guard (get(e, "AXRole") as? String) == "AXButton" else { return false }
  let t = text(e); seen.append(t)
  guard t.contains(a[1]) else { return false }
  let r = rect(e); print("pressed", t, r); click(CGPoint(x: r.midX, y: r.midY)); return true
}
if !ok { print("not found", a[1], "in", seen.filter { !$0.isEmpty }) }
