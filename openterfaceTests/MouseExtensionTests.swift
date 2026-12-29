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

import XCTest
@testable import openterface

/// Tests for the mouse extension (Button 4/5 + AC Pan), mirroring the Rust
/// core packet golden tests.
final class MouseExtensionTests: XCTestCase {

    // MARK: - Packet builders

    func testLegacyAbsoluteFrameKeepsModeByteAndStripsSideButtons() {
        let command = MouseMapper.buildAbsoluteMouseCommand(
            x: 2048,
            y: 2048,
            mouseEvent: 0x1F,
            wheelMovement: 0x01,
            horizontalPan: 5,
            mouseExtensionEnabled: false
        )
        XCTAssertEqual(command, [0x57, 0xAB, 0x00, 0x04, 0x07, 0x02, 0x07, 0x00, 0x08, 0x00, 0x08, 0x01])
        // sendAsyncCommand appends the checksum; frame length is unchanged.
        let full = SerialProtocolCommands.createCommand(from: command)
        XCTAssertEqual(full.count, 13)
        XCTAssertEqual(full.last, SerialProtocolCommands.calculateChecksum(for: command))
    }

    func testExtendedAbsoluteFrameCarriesHPanAndSideButtons() {
        let command = MouseMapper.buildAbsoluteMouseCommand(
            x: 2048,
            y: 1024,
            mouseEvent: 0x18,
            wheelMovement: 0x02,
            horizontalPan: -3,
            mouseExtensionEnabled: true
        )
        // Payload: [hpan | buttons | x_lo | x_hi | y_lo | y_hi | wheel]
        XCTAssertEqual(command, [0x57, 0xAB, 0x00, 0x04, 0x07, 0xFD, 0x18, 0x00, 0x08, 0x00, 0x04, 0x02])
        XCTAssertEqual(SerialProtocolCommands.createCommand(from: command).count, 13)
    }

    func testExtendedAbsoluteFrameWithZeroHPanDoesNotFallBackToModeByte() {
        let command = MouseMapper.buildAbsoluteMouseCommand(
            x: 0,
            y: 0,
            mouseEvent: 0x01,
            wheelMovement: 0x00,
            horizontalPan: 0,
            mouseExtensionEnabled: true
        )
        XCTAssertEqual(command[5], 0x00, "extended data[0] is hpan (0), never the legacy 0x02 mode byte")
        XCTAssertNotEqual(command[5], SerialProtocolCommands.Mouse.ABSOLUTE_MODE)
    }

    func testLegacyRelativeFrameKeepsModeByteAndStripsSideButtons() {
        let command = MouseMapper.buildRelativeMouseCommand(
            dx: 10,
            dy: -20,
            mouseEvent: 0x18,
            wheelMovement: 0x01,
            horizontalPan: 4,
            mouseExtensionEnabled: false
        )
        XCTAssertEqual(command, [0x57, 0xAB, 0x00, 0x05, 0x05, 0x01, 0x00, 0x0A, 0xEC, 0x01])
        XCTAssertEqual(SerialProtocolCommands.createCommand(from: command).count, 11)
    }

    func testExtendedRelativeFrameCarriesHPanAndSideButtons() {
        let command = MouseMapper.buildRelativeMouseCommand(
            dx: 10,
            dy: -20,
            mouseEvent: 0x18,
            wheelMovement: 0x01,
            horizontalPan: -5,
            mouseExtensionEnabled: true
        )
        // Payload: [hpan | buttons | dx | dy | wheel]
        XCTAssertEqual(command, [0x57, 0xAB, 0x00, 0x05, 0x05, 0xFB, 0x18, 0x0A, 0xEC, 0x01])
        XCTAssertEqual(SerialProtocolCommands.createCommand(from: command).last,
                       SerialProtocolCommands.calculateChecksum(for: command))
    }

    func testHorizontalPanByteClampsToInt8() {
        XCTAssertEqual(MouseMapper.horizontalPanByte(0), 0x00)
        XCTAssertEqual(MouseMapper.horizontalPanByte(127), 0x7F)
        XCTAssertEqual(MouseMapper.horizontalPanByte(300), 0x7F)
        XCTAssertEqual(MouseMapper.horizontalPanByte(-1), 0xFF)
        XCTAssertEqual(MouseMapper.horizontalPanByte(-128), 0x80)
        XCTAssertEqual(MouseMapper.horizontalPanByte(-300), 0x80)
    }

    func testRelativeAxisByteMatchesLegacyEncoding() {
        XCTAssertEqual(MouseMapper.relativeAxisByte(0), 0x00)
        XCTAssertEqual(MouseMapper.relativeAxisByte(10), 0x0A)
        XCTAssertEqual(MouseMapper.relativeAxisByte(200), 0x7F)
        XCTAssertEqual(MouseMapper.relativeAxisByte(-20), 0xEC)
        XCTAssertEqual(MouseMapper.relativeAxisByte(-200), 0x80)
    }

    // MARK: - Capability negotiation

    func testGetInfoResponseCapabilityParsing() {
        let capabilities: UInt8 = 0x01
        var response: [UInt8] = [0x57, 0xAB, 0x00, 0x81, 0x08,
                                 0x01, 0x01, 0x00, 0x05, capabilities, 0x00, 0x00, 0x00]
        response.append(SerialProtocolCommands.calculateChecksum(for: response))
        let data = Data(response)
        XCTAssertEqual(data.count, 14)

        XCTAssertEqual(SerialProtocolCommands.DeviceInfo.capabilities(fromHidInfoResponse: data), capabilities)
        XCTAssertTrue(SerialProtocolCommands.DeviceInfo.mouseExtensionSupported(fromHidInfoResponse: data))
    }

    func testLegacyGetInfoResponseDisablesMouseExtension() {
        var response: [UInt8] = [0x57, 0xAB, 0x00, 0x81, 0x08,
                                 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
        response.append(SerialProtocolCommands.calculateChecksum(for: response))
        XCTAssertFalse(SerialProtocolCommands.DeviceInfo.mouseExtensionSupported(fromHidInfoResponse: Data(response)))
    }

    func testShortGetInfoResponseIsTreatedAsLegacy() {
        let short = Data([0x57, 0xAB, 0x00, 0x81, 0x08, 0x01, 0x01, 0x00, 0x01])
        XCTAssertEqual(SerialProtocolCommands.DeviceInfo.capabilities(fromHidInfoResponse: short), 0)
        XCTAssertFalse(SerialProtocolCommands.DeviceInfo.mouseExtensionSupported(fromHidInfoResponse: short))
    }

    // MARK: - Horizontal scroll accumulator

    func testPanAccumulatorAccumulatesPrecisePointsIntoLines() {
        var accumulator = ScrollPanAccumulator()
        XCTAssertEqual(accumulator.consume(deltaX: 20, precise: true), 0)
        XCTAssertEqual(accumulator.consume(deltaX: 20, precise: true), 1)
        XCTAssertEqual(accumulator.consume(deltaX: 20, precise: true), 0)
        XCTAssertEqual(accumulator.consume(deltaX: 20, precise: true), 1)
    }

    func testPanAccumulatorKeepsNegativeRemainder() {
        var accumulator = ScrollPanAccumulator()
        XCTAssertEqual(accumulator.consume(deltaX: -50, precise: true), -1)
        XCTAssertEqual(accumulator.consume(deltaX: -30, precise: true), -1)
        XCTAssertEqual(accumulator.consume(deltaX: 5, precise: true), 0)
    }

    func testPanAccumulatorHandlesDiscreteWheelLines() {
        var accumulator = ScrollPanAccumulator()
        XCTAssertEqual(accumulator.consume(deltaX: 3, precise: false), 3)
        XCTAssertEqual(accumulator.consume(deltaX: -1, precise: false), -1)
        XCTAssertEqual(accumulator.consume(deltaX: 0, precise: false), 0)
    }

    func testPanAccumulatorIgnoresNonFiniteDeltas() {
        var accumulator = ScrollPanAccumulator()
        XCTAssertEqual(accumulator.consume(deltaX: .nan, precise: true), 0)
        XCTAssertEqual(accumulator.consume(deltaX: .infinity, precise: true), 0)
        XCTAssertEqual(accumulator.consume(deltaX: -.infinity, precise: false), 0)
        XCTAssertEqual(accumulator.consume(deltaX: 40, precise: true), 1)
    }

    func testPanAccumulatorDropsRemainderWhenGestureEnds() {
        var accumulator = ScrollPanAccumulator()
        XCTAssertEqual(accumulator.consume(deltaX: 30, precise: true), 0)
        XCTAssertEqual(accumulator.consume(deltaX: 0, precise: true, isEnded: true), 0)
        XCTAssertEqual(accumulator.consume(deltaX: 20, precise: true), 0, "ended gesture drops the 30pt remainder")
        XCTAssertEqual(accumulator.consume(deltaX: 20, precise: true), 1)
    }

    // MARK: - Button mapping

    func testButtonNumberMapping() {
        XCTAssertEqual(MouseButtonMapper.bit(forButtonNumber: 0), 0x01)
        XCTAssertEqual(MouseButtonMapper.bit(forButtonNumber: 1), 0x02)
        XCTAssertEqual(MouseButtonMapper.bit(forButtonNumber: 2), 0x04)
        XCTAssertEqual(MouseButtonMapper.bit(forButtonNumber: 3), 0x08)
        XCTAssertEqual(MouseButtonMapper.bit(forButtonNumber: 4), 0x10)
        XCTAssertNil(MouseButtonMapper.bit(forButtonNumber: 5))
        XCTAssertNil(MouseButtonMapper.bit(forButtonNumber: -1))
    }

    func testHIDButtonUsageMapping() {
        XCTAssertEqual(MouseButtonMapper.bit(forHIDButtonUsage: 1), 0x01)
        XCTAssertEqual(MouseButtonMapper.bit(forHIDButtonUsage: 2), 0x02)
        XCTAssertEqual(MouseButtonMapper.bit(forHIDButtonUsage: 3), 0x04)
        XCTAssertEqual(MouseButtonMapper.bit(forHIDButtonUsage: 4), 0x08)
        XCTAssertEqual(MouseButtonMapper.bit(forHIDButtonUsage: 5), 0x10)
        XCTAssertNil(MouseButtonMapper.bit(forHIDButtonUsage: 0))
        XCTAssertNil(MouseButtonMapper.bit(forHIDButtonUsage: 6))
    }

    func testPressedMouseButtonsMask() {
        XCTAssertEqual(MouseButtonMapper.mask(fromPressedMouseButtons: 0), 0x00)
        XCTAssertEqual(MouseButtonMapper.mask(fromPressedMouseButtons: 0b0000_0001), 0x01)
        XCTAssertEqual(MouseButtonMapper.mask(fromPressedMouseButtons: 0b0000_0110), 0x06)
        XCTAssertEqual(MouseButtonMapper.mask(fromPressedMouseButtons: 0b0001_1111), 0x1F)
        // Bits beyond Button 5 are dropped.
        XCTAssertEqual(MouseButtonMapper.mask(fromPressedMouseButtons: 0b0110_0000), 0x00)
    }
}
