import Foundation
import InputKit

/// `GameInputEvent` → the array `omniplay-input.js` consumes. Pure so it is testable without WebKit.
enum WebInputEncoder {
    /// `origin` is where the page starts in the host view.
    static func objects(_ events: [GameInputEvent], origin: CGPoint = .zero) -> [[String: Any]] {
        let (left, top) = (Double(origin.x), Double(origin.y))
        return events.map { event in
            switch event {
            case let .keyDown(key): ["t": "key", "down": true, "code": key.rawValue, "key": key.domKey, "keyCode": key.domKeyCode]
            case let .keyUp(key): ["t": "key", "down": false, "code": key.rawValue, "key": key.domKey, "keyCode": key.domKeyCode]
            case let .pointerMove(x, y): ["t": "pointer", "phase": "move", "x": x - left, "y": y - top, "button": "primary"]
            case let .pointerDown(button, x, y): ["t": "pointer", "phase": "down", "x": x - left, "y": y - top, "button": button.rawValue]
            case let .pointerUp(button, x, y): ["t": "pointer", "phase": "up", "x": x - left, "y": y - top, "button": button.rawValue]
            case let .controllerButton(button, pressed): ["t": "pad", "button": button.rawValue, "pressed": pressed]
            case let .controllerAxis(axis, value): ["t": "axis", "axis": axis.rawValue, "value": Double(value)]
            case let .text(text): ["t": "text", "text": String(text.prefix(64))]
            }
        }
    }
}
