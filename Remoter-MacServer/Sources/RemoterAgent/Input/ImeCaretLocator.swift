import AppKit
import ApplicationServices

/// 读取被控端当前焦点输入框的光标（插入点）矩形，供控制端把组词回显 / 候选框摆在光标旁边。
/// 依赖「辅助功能」权限；读不到（权限缺失、自绘输入框、应用无响应）时返回 nil，调用方退回固定位置。
enum ImeCaretLocator {
    /// 返回全局屏幕坐标（左上角为原点，与 CGEvent 一致，单位 point）下的光标矩形。
    static func caretRect() -> CGRect? {
        guard AXIsProcessTrusted() else { return nil }

        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.2)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else { return nil }
        let element = focusedRef as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.2)

        if let caret = caretRectFromSelection(of: element) { return caret }
        return fieldRect(of: element)
    }

    private static func caretRectFromSelection(of element: AXUIElement) -> CGRect? {
        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let rangeRef, CFGetTypeID(rangeRef) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(rangeRef as! AXValue, .cfRange, &range) else { return nil }

        // 插入点（长度 0）在多数原生输入框里能直接取到有高度的矩形。
        if let rect = bounds(of: element, range: CFRange(location: range.location + range.length, length: 0)),
           rect.height > 0 {
            return rect
        }
        // 部分应用对长度 0 返回空矩形：改取插入点前一个字符，用它的右边缘作为光标位置。
        let end = range.location + range.length
        if end > 0, let prev = bounds(of: element, range: CFRange(location: end - 1, length: 1)), prev.height > 0 {
            return CGRect(x: prev.maxX, y: prev.minY, width: 0, height: prev.height)
        }
        return nil
    }

    private static func bounds(of element: AXUIElement, range: CFRange) -> CGRect? {
        var r = range
        guard let param = AXValueCreate(.cfRange, &r) else { return nil }
        var out: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, kAXBoundsForRangeParameterizedAttribute as CFString, param, &out) == .success,
              let out, CFGetTypeID(out) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(out as! AXValue, .cgRect, &rect),
              rect.origin.x.isFinite, rect.origin.y.isFinite, rect.height.isFinite else { return nil }
        return rect
    }

    /// 读不到光标时退而求其次：用输入框自身的位置（左上角、整框高度），候选框至少出现在输入框附近。
    private static func fieldRect(of element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(), CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return nil }
        var pos = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posRef as! AXValue, .cgPoint, &pos),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &size),
              size.width > 0, size.height > 0, size.height < 400 else { return nil }
        return CGRect(x: pos.x + 8, y: pos.y, width: 0, height: size.height)
    }
}
