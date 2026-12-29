/*
* ========================================================================== *
*                                                                            *
*    This file is part of the Openterface Mini KVM                           *
*                                                                            *
*    Copyright (C) 2024   <info@openterface.com>                             *
*                                                                            *
*    This program is free software: you can redistribute it and/or modify    *
*    it under the terms of the GNU General Public License as published by    *
*    the Free Software Foundation version 3.                                 *
*                                                                            *
*    This program is distributed in the hope that it will be useful, but     *
*    WITHOUT ANY WARRANTY; without even the implied warranty of              *
*    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU        *
*    General Public License for more details.                                *
*                                                                            *
*    You should have received a copy of the GNU General Public License       *
*    along with this program. If not, see <http://www.gnu.org/licenses/>.    *
*                                                                            *
* ========================================================================== *
*/

import Foundation

/// Maps host mouse button identities to CH9329 button bits.
enum MouseButtonMapper {
    /// AppKit `NSEvent.buttonNumber`: 0 = left, 1 = right, 2 = middle/other,
    /// 3 = Button 4 (Back), 4 = Button 5 (Forward). Higher buttons are ignored.
    static func bit(forButtonNumber buttonNumber: Int) -> UInt8? {
        switch buttonNumber {
        case 0: return SerialProtocolCommands.Mouse.BUTTON_LEFT
        case 1: return SerialProtocolCommands.Mouse.BUTTON_RIGHT
        case 2: return SerialProtocolCommands.Mouse.BUTTON_MIDDLE
        case 3: return SerialProtocolCommands.Mouse.BUTTON_BACK
        case 4: return SerialProtocolCommands.Mouse.BUTTON_FORWARD
        default: return nil
        }
    }

    /// IOKit HID Button page usage: 1 = left, 2 = right, 3 = middle,
    /// 4 = Button 4 (Back), 5 = Button 5 (Forward).
    static func bit(forHIDButtonUsage usage: Int) -> UInt8? {
        switch usage {
        case 1: return SerialProtocolCommands.Mouse.BUTTON_LEFT
        case 2: return SerialProtocolCommands.Mouse.BUTTON_RIGHT
        case 3: return SerialProtocolCommands.Mouse.BUTTON_MIDDLE
        case 4: return SerialProtocolCommands.Mouse.BUTTON_BACK
        case 5: return SerialProtocolCommands.Mouse.BUTTON_FORWARD
        default: return nil
        }
    }

    /// Bit `n` of `NSEvent.pressedMouseButtons` is mouse button number `n`.
    /// Converts the system bitmask into CH9329 button bits (buttons beyond 5 dropped).
    static func mask(fromPressedMouseButtons pressed: Int) -> UInt8 {
        var mask: UInt8 = 0
        if (pressed & (1 << 0)) != 0 { mask |= SerialProtocolCommands.Mouse.BUTTON_LEFT }
        if (pressed & (1 << 1)) != 0 { mask |= SerialProtocolCommands.Mouse.BUTTON_RIGHT }
        if (pressed & (1 << 2)) != 0 { mask |= SerialProtocolCommands.Mouse.BUTTON_MIDDLE }
        if (pressed & (1 << 3)) != 0 { mask |= SerialProtocolCommands.Mouse.BUTTON_BACK }
        if (pressed & (1 << 4)) != 0 { mask |= SerialProtocolCommands.Mouse.BUTTON_FORWARD }
        return mask
    }

    /// Button bits the connected firmware understands. Button 4/5 are stripped
    /// until a GET_INFO (0x81) reply advertises `CAP_MOUSE_EXT`.
    static var supportedButtonMask: UInt8 {
        SerialPortStatus.shared.supportsMouseExtension
            ? SerialProtocolCommands.Mouse.BUTTON_MASK_EXTENDED
            : SerialProtocolCommands.Mouse.BUTTON_MASK_LEGACY
    }
}

/// Converts macOS horizontal scroll deltas into AC Pan lines for the extended
/// mouse frame. Mirrors the Rust `WheelAccumulator`: discrete wheels report
/// lines, precise devices (trackpad / Magic Mouse) report points that are
/// accumulated into whole lines while keeping the fractional remainder.
struct ScrollPanAccumulator {
    static let pointsPerLine: CGFloat = 40.0

    private var remainder: CGFloat = 0

    mutating func reset() {
        remainder = 0
    }

    /// Feeds one scroll event's horizontal delta.
    /// - Parameters:
    ///   - deltaX: `NSEvent.scrollingDeltaX`; positive maps to AC Pan positive
    ///     (pan right) in the extended frame.
    ///   - precise: `NSEvent.hasPreciseScrollingDeltas`.
    ///   - isEnded: gesture / momentum phase ended; drops any pending remainder.
    /// - Returns: whole AC Pan lines, positive = pan right.
    mutating func consume(deltaX: CGFloat, precise: Bool, isEnded: Bool = false) -> Int {
        defer { if isEnded { remainder = 0 } }
        guard deltaX.isFinite else { return 0 }
        if !precise {
            return Int(deltaX.rounded())
        }
        remainder += deltaX
        let lines = Int(remainder / Self.pointsPerLine)
        if lines != 0 {
            remainder -= CGFloat(lines) * Self.pointsPerLine
        }
        return lines
    }
}

class MouseMapper {
    private var serialPortManager: SerialPortManagerProtocol { DependencyContainer.shared.resolve(SerialPortManagerProtocol.self) }
    private var  logger: LoggerProtocol = DependencyContainer.shared.resolve(LoggerProtocol.self)

    // MARK: - Packet Builders (pure, unit-testable)

    /// Encodes horizontal pan as a two's-complement int8 byte, clamped to -128...127.
    static func horizontalPanByte(_ horizontalPan: Int) -> UInt8 {
        return UInt8(bitPattern: Int8(clamping: horizontalPan))
    }

    /// Relative-axis encoding shared by dx/dy:
    /// 0 = no movement, 0x01...0x7F = positive, 0x80...0xFF = negative.
    static func relativeAxisByte(_ value: Int) -> UInt8 {
        if value >= 0 {
            return UInt8(min(value, 0x7F))
        }
        return UInt8(0x100 + max(value, -0x80))
    }

    /// Builds an absolute mouse command without checksum (sendAsyncCommand appends it).
    ///
    /// Legacy frame payload: `[0x02][buttons][x_lo][x_hi][y_lo][y_hi][wheel]`.
    /// Extended frame payload: `[hpan][buttons][x_lo][x_hi][y_lo][y_hi][wheel]` where
    /// `hpan` replaces the mode byte and buttons may set bit3 (Back) / bit4 (Forward).
    static func buildAbsoluteMouseCommand(
        x: Int,
        y: Int,
        mouseEvent: UInt8,
        wheelMovement: UInt8,
        horizontalPan: Int = 0,
        mouseExtensionEnabled: Bool
    ) -> [UInt8] {
        let buttonMask = mouseExtensionEnabled
            ? SerialProtocolCommands.Mouse.BUTTON_MASK_EXTENDED
            : SerialProtocolCommands.Mouse.BUTTON_MASK_LEGACY
        let firstDataByte = mouseExtensionEnabled
            ? horizontalPanByte(horizontalPan)
            : SerialProtocolCommands.Mouse.ABSOLUTE_MODE

        var command: [UInt8] = SerialProtocolCommands.Mouse.ABSOLUTE_HEADER
        command.append(firstDataByte)
        command.append(mouseEvent & buttonMask)
        command.append(UInt8(x & 0xFF))
        command.append(UInt8((x >> 8) & 0xFF))
        command.append(UInt8(y & 0xFF))
        command.append(UInt8((y >> 8) & 0xFF))
        command.append(wheelMovement)
        return command
    }

    /// Builds a relative mouse command without checksum.
    ///
    /// Legacy frame payload: `[0x01][buttons][dx][dy][wheel]`.
    /// Extended frame payload: `[hpan][buttons][dx][dy][wheel]`.
    static func buildRelativeMouseCommand(
        dx: Int,
        dy: Int,
        mouseEvent: UInt8,
        wheelMovement: UInt8,
        horizontalPan: Int = 0,
        mouseExtensionEnabled: Bool
    ) -> [UInt8] {
        let buttonMask = mouseExtensionEnabled
            ? SerialProtocolCommands.Mouse.BUTTON_MASK_EXTENDED
            : SerialProtocolCommands.Mouse.BUTTON_MASK_LEGACY
        let firstDataByte = mouseExtensionEnabled
            ? horizontalPanByte(horizontalPan)
            : SerialProtocolCommands.Mouse.RELATIVE_MODE

        var command: [UInt8] = SerialProtocolCommands.Mouse.RELATIVE_HEADER
        command.append(firstDataByte)
        command.append(mouseEvent & buttonMask)
        command.append(relativeAxisByte(dx))
        command.append(relativeAxisByte(dy))
        command.append(wheelMovement)
        return command
    }

    // MARK: - Sending

    private var mouseExtensionEnabled: Bool {
        SerialPortStatus.shared.supportsMouseExtension
    }

    func handleAbsoluteMouseAction(
        x: Int,
        y: Int,
        mouseEvent: UInt8 = 0x00,
        wheelMovement: UInt8 = 0x00,
        horizontalPan: Int = 0
    ) {
        let command = MouseMapper.buildAbsoluteMouseCommand(
            x: x,
            y: y,
            mouseEvent: mouseEvent,
            wheelMovement: wheelMovement,
            horizontalPan: horizontalPan,
            mouseExtensionEnabled: mouseExtensionEnabled
        )
        serialPortManager.sendAsyncCommand(command: command)
    }
    
    func handleRelativeMouseAction(
        dx: Int,
        dy: Int,
        mouseEvent: UInt8 = 0x00,
        wheelMovement: UInt8 = 0x00,
        horizontalPan: Int = 0,
        dragged: Bool = false
    ) {
        let command = MouseMapper.buildRelativeMouseCommand(
            dx: dx,
            dy: dy,
            mouseEvent: mouseEvent,
            wheelMovement: wheelMovement,
            horizontalPan: horizontalPan,
            mouseExtensionEnabled: mouseExtensionEnabled
        )
        serialPortManager.sendAsyncCommand(command: command)
    }
    
    func translateRelativeMovement(value: Int) -> UInt8 {
        return MouseMapper.relativeAxisByte(value)
    }
    
    func logCommand(cmd: [UInt8]) {
        let formattedCmd = cmd.map { String(format: "0x%02X", $0) }.joined(separator: ", ")
        logger.log(content: "Command Sent: [\(formattedCmd)]")
    }
    
    func relativeMouse2BottomRight() {
        for _ in 1...5 {
            handleRelativeMouseAction(dx: 0x7F, dy: 0x7F)
        }
    }
    
    func relativeMouse2TopLeft() {
        for _ in 1...5 {
            handleRelativeMouseAction(dx: -0x7F, dy: -0x7F)
        }
    }
    
    func relativeMouse2BottomLeft() {
        for _ in 1...5 {
            handleRelativeMouseAction(dx: -0x7F, dy: 0x7F)
        }
    }
    
    func relativeMouse2TopRight() {
        for _ in 1...5 {
            handleRelativeMouseAction(dx: 0x7F, dy: -0x7F)
        }
    }
}
