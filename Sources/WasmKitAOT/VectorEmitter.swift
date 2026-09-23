// Compiling the SIMD instructions.
//
// A `v128` value is an `AOTVector` (see `AOTVector.swift`), and a lane-wise operation is emitted
// as the Swift SIMD expression for it, so that the Swift compiler keeps the value in a vector
// register and emits the machine's vector instruction. The operations whose Wasm rules are not an
// ordinary Swift expression -- saturating arithmetic, `min` and `max` and their NaN behaviour,
// `swizzle`, `popcnt`, the reductions and the float-to-integer conversions -- are methods on
// `AOTVector` instead, so there is one place to get them right.
//
// What is not compiled: the relaxed SIMD instructions, whose results the specification leaves
// open and which the interpreter is the only definition of here.

import WasmParser
import WasmTypes

extension FunctionEmitter {
    // MARK: - Building blocks

    /// Pushes a `v128` value.
    mutating func pushVector(_ expression: String) {
        push(temporary(.v128, expression))
    }

    /// Emits a one-operand instruction, `build` taking the operand.
    mutating func vectorUnary(_ build: (String) -> String) {
        let a = pop()
        pushVector(build(read(a)))
    }

    /// Emits a two-operand instruction, `build` taking them in Wasm order.
    mutating func vectorBinary(_ build: (String, String) -> String) {
        let b = pop()
        let a = pop()
        pushVector(build(read(a), read(b)))
    }

    /// Emits an instruction whose operand is a vector and whose result is a scalar of `type`.
    mutating func vectorTest(_ type: ValueType, _ build: (String) -> String) {
        let a = pop()
        push(temporary(type, build(read(a))))
    }

    /// A lane-wise comparison, whose result has all bits of a lane set where it holds.
    mutating func vectorCompare(_ mask: String, _ view: String, _ op: String) {
        vectorBinary { "AOTVector.\(mask)(\($0).\(view) \(op) \($1).\(view))" }
    }

    /// A lane-wise operation that is a Swift operator on integer lanes.
    mutating func vectorLanewise(_ view: String, _ op: String) {
        vectorBinary { "AOTVector(lanes: \($0).\(view) \(op) \($1).\(view))" }
    }

    /// A lane-wise operation that is a Swift operator on floating-point lanes.
    mutating func vectorFloatBinary(_ initializer: String, _ view: String, _ op: String) {
        vectorBinary { "AOTVector(\(initializer): \($0).\(view) \(op) \($1).\(view))" }
    }

    /// `min` or `max` on integer lanes.
    mutating func vectorPointwise(_ direction: String, _ view: String) {
        let function = direction == "min" ? "pointwiseMin" : "pointwiseMax"
        vectorBinary { "AOTVector(lanes: \(function)(\($0).\(view), \($1).\(view)))" }
    }

    /// A lane-wise operation that goes through a helper on `AOTVector` returning lanes.
    mutating func vectorHelper(_ name: String, _ view: String) {
        vectorBinary { "AOTVector(lanes: AOTVector.\(name)(\($0).\(view), \($1).\(view)))" }
    }

    /// A shift, whose count Wasm takes modulo the lane width.
    mutating func vectorShift(_ view: String, _ lanes: String, _ scalar: String, _ mask: Int, _ op: String) {
        let count = pop()
        let a = pop()
        let amount = "\(lanes)(repeating: \(scalar)(truncatingIfNeeded: \(read(count)) & \(mask)))"
        pushVector("AOTVector(lanes: \(read(a)).\(view) \(op) \(amount))")
    }

    /// `i8x16.splat` and its siblings: every lane the same scalar.
    mutating func vectorSplat(_ initializer: String, _ lanes: String, _ convert: (String) -> String) {
        let a = pop()
        let scalar = read(a)
        pushVector("AOTVector(\(initializer): \(lanes)(repeating: \(convert(scalar))))")
    }

    // MARK: - Constants

    /// `v128.const`, whose bytes are little-endian.
    mutating func emitVectorConst(_ value: V128) {
        var lo: UInt64 = 0
        var hi: UInt64 = 0
        for index in 0..<8 {
            lo |= UInt64(value.bytes[index]) << (8 * UInt64(index))
            hi |= UInt64(value.bytes[index + 8]) << (8 * UInt64(index))
        }
        pushVector("AOTVector(lo: \(Self.hex(lo)), hi: \(Self.hex(hi)))")
    }

    static func hex(_ value: UInt64) -> String { "0x" + String(value, radix: 16) }

    // MARK: - Instructions

    mutating func emitSimd(_ simd: Instruction.Simd) throws(UnsupportedFeature) {
        switch simd {
        // MARK: Bitwise
        //
        // Two 64-bit lanes, which is one vector instruction whatever the operation's nominal
        // lane width.
        case .v128Not: vectorUnary { "AOTVector(lanes: ~\($0).i64x2)" }
        case .v128And: vectorLanewise("i64x2", "&")
        case .v128Or: vectorLanewise("i64x2", "|")
        case .v128Xor: vectorLanewise("i64x2", "^")
        case .v128Andnot: vectorBinary { "AOTVector(lanes: \($0).i64x2 & ~\($1).i64x2)" }
        case .v128AnyTrue: vectorTest(.i32) { "\($0).anyTrue" }
        case .v128Bitselect:
            let mask = pop()
            let b = pop()
            let a = pop()
            pushVector("AOTVector.bitselect(\(read(a)), \(read(b)), \(read(mask)))")

        // MARK: Comparisons
        case .i8x16Eq: vectorCompare("mask16", "i8x16", ".==")
        case .i8x16Ne: vectorCompare("mask16", "i8x16", ".!=")
        case .i8x16LtS: vectorCompare("mask16", "i8x16s", ".<")
        case .i8x16LtU: vectorCompare("mask16", "i8x16", ".<")
        case .i8x16GtS: vectorCompare("mask16", "i8x16s", ".>")
        case .i8x16GtU: vectorCompare("mask16", "i8x16", ".>")
        case .i8x16LeS: vectorCompare("mask16", "i8x16s", ".<=")
        case .i8x16LeU: vectorCompare("mask16", "i8x16", ".<=")
        case .i8x16GeS: vectorCompare("mask16", "i8x16s", ".>=")
        case .i8x16GeU: vectorCompare("mask16", "i8x16", ".>=")
        case .i16x8Eq: vectorCompare("mask8", "i16x8", ".==")
        case .i16x8Ne: vectorCompare("mask8", "i16x8", ".!=")
        case .i16x8LtS: vectorCompare("mask8", "i16x8s", ".<")
        case .i16x8LtU: vectorCompare("mask8", "i16x8", ".<")
        case .i16x8GtS: vectorCompare("mask8", "i16x8s", ".>")
        case .i16x8GtU: vectorCompare("mask8", "i16x8", ".>")
        case .i16x8LeS: vectorCompare("mask8", "i16x8s", ".<=")
        case .i16x8LeU: vectorCompare("mask8", "i16x8", ".<=")
        case .i16x8GeS: vectorCompare("mask8", "i16x8s", ".>=")
        case .i16x8GeU: vectorCompare("mask8", "i16x8", ".>=")
        case .i32x4Eq: vectorCompare("mask4", "i32x4", ".==")
        case .i32x4Ne: vectorCompare("mask4", "i32x4", ".!=")
        case .i32x4LtS: vectorCompare("mask4", "i32x4s", ".<")
        case .i32x4LtU: vectorCompare("mask4", "i32x4", ".<")
        case .i32x4GtS: vectorCompare("mask4", "i32x4s", ".>")
        case .i32x4GtU: vectorCompare("mask4", "i32x4", ".>")
        case .i32x4LeS: vectorCompare("mask4", "i32x4s", ".<=")
        case .i32x4LeU: vectorCompare("mask4", "i32x4", ".<=")
        case .i32x4GeS: vectorCompare("mask4", "i32x4s", ".>=")
        case .i32x4GeU: vectorCompare("mask4", "i32x4", ".>=")
        case .i64x2Eq: vectorCompare("mask2", "i64x2", ".==")
        case .i64x2Ne: vectorCompare("mask2", "i64x2", ".!=")
        case .i64x2LtS: vectorCompare("mask2", "i64x2s", ".<")
        case .i64x2GtS: vectorCompare("mask2", "i64x2s", ".>")
        case .i64x2LeS: vectorCompare("mask2", "i64x2s", ".<=")
        case .i64x2GeS: vectorCompare("mask2", "i64x2s", ".>=")
        case .f32x4Eq: vectorCompare("mask4", "f32x4", ".==")
        case .f32x4Ne: vectorCompare("mask4", "f32x4", ".!=")
        case .f32x4Lt: vectorCompare("mask4", "f32x4", ".<")
        case .f32x4Gt: vectorCompare("mask4", "f32x4", ".>")
        case .f32x4Le: vectorCompare("mask4", "f32x4", ".<=")
        case .f32x4Ge: vectorCompare("mask4", "f32x4", ".>=")
        case .f64x2Eq: vectorCompare("mask2", "f64x2", ".==")
        case .f64x2Ne: vectorCompare("mask2", "f64x2", ".!=")
        case .f64x2Lt: vectorCompare("mask2", "f64x2", ".<")
        case .f64x2Gt: vectorCompare("mask2", "f64x2", ".>")
        case .f64x2Le: vectorCompare("mask2", "f64x2", ".<=")
        case .f64x2Ge: vectorCompare("mask2", "f64x2", ".>=")

        // MARK: Splat
        case .i8x16Splat: vectorSplat("lanes", "SIMD16<UInt8>", { "UInt8(truncatingIfNeeded: \($0))" })
        case .i16x8Splat: vectorSplat("lanes", "SIMD8<UInt16>", { "UInt16(truncatingIfNeeded: \($0))" })
        case .i32x4Splat: vectorSplat("lanes", "SIMD4<UInt32>", { "\($0)" })
        case .i64x2Splat: vectorSplat("lanes", "SIMD2<UInt64>", { "\($0)" })
        case .f32x4Splat: vectorSplat("f32x4", "SIMD4<Float>", { $0 })
        case .f64x2Splat: vectorSplat("f64x2", "SIMD2<Double>", { $0 })

        // MARK: Integer arithmetic
        case .i8x16Add: vectorLanewise("i8x16", "&+")
        case .i8x16Sub: vectorLanewise("i8x16", "&-")
        case .i8x16Neg: vectorUnary { "AOTVector(lanes: SIMD16<Int8>.zero &- \($0).i8x16s)" }
        case .i8x16Abs: vectorUnary { "AOTVector(lanes: AOTVector.abs(\($0).i8x16s))" }
        case .i8x16MinS: vectorPointwise("min", "i8x16s")
        case .i8x16MinU: vectorPointwise("min", "i8x16")
        case .i8x16MaxS: vectorPointwise("max", "i8x16s")
        case .i8x16MaxU: vectorPointwise("max", "i8x16")
        case .i8x16AddSatS: vectorHelper("addSat", "i8x16s")
        case .i8x16AddSatU: vectorHelper("addSat", "i8x16")
        case .i8x16SubSatS: vectorHelper("subSat", "i8x16s")
        case .i8x16SubSatU: vectorHelper("subSat", "i8x16")
        case .i8x16AvgrU: vectorHelper("avgr", "i8x16")
        case .i16x8Add: vectorLanewise("i16x8", "&+")
        case .i16x8Sub: vectorLanewise("i16x8", "&-")
        case .i16x8Mul: vectorLanewise("i16x8", "&*")
        case .i16x8Neg: vectorUnary { "AOTVector(lanes: SIMD8<Int16>.zero &- \($0).i16x8s)" }
        case .i16x8Abs: vectorUnary { "AOTVector(lanes: AOTVector.abs(\($0).i16x8s))" }
        case .i16x8MinS: vectorPointwise("min", "i16x8s")
        case .i16x8MinU: vectorPointwise("min", "i16x8")
        case .i16x8MaxS: vectorPointwise("max", "i16x8s")
        case .i16x8MaxU: vectorPointwise("max", "i16x8")
        case .i16x8AddSatS: vectorHelper("addSat", "i16x8s")
        case .i16x8AddSatU: vectorHelper("addSat", "i16x8")
        case .i16x8SubSatS: vectorHelper("subSat", "i16x8s")
        case .i16x8SubSatU: vectorHelper("subSat", "i16x8")
        case .i16x8AvgrU: vectorHelper("avgr", "i16x8")
        case .i32x4Add: vectorLanewise("i32x4", "&+")
        case .i32x4Sub: vectorLanewise("i32x4", "&-")
        case .i32x4Mul: vectorLanewise("i32x4", "&*")
        case .i32x4Neg: vectorUnary { "AOTVector(lanes: SIMD4<Int32>.zero &- \($0).i32x4s)" }
        case .i32x4Abs: vectorUnary { "AOTVector(lanes: AOTVector.abs(\($0).i32x4s))" }
        case .i32x4MinS: vectorPointwise("min", "i32x4s")
        case .i32x4MinU: vectorPointwise("min", "i32x4")
        case .i32x4MaxS: vectorPointwise("max", "i32x4s")
        case .i32x4MaxU: vectorPointwise("max", "i32x4")
        case .i64x2Add: vectorLanewise("i64x2", "&+")
        case .i64x2Sub: vectorLanewise("i64x2", "&-")
        case .i64x2Mul: vectorLanewise("i64x2", "&*")
        case .i64x2Neg: vectorUnary { "AOTVector(lanes: SIMD2<Int64>.zero &- \($0).i64x2s)" }
        case .i64x2Abs: vectorUnary { "AOTVector(lanes: AOTVector.abs(\($0).i64x2s))" }
        case .i8x16Popcnt: vectorUnary { "AOTVector.popcnt(\($0).i8x16)" }
        case .i8x16Swizzle: vectorBinary { "AOTVector.swizzle(\($0).i8x16, \($1).i8x16)" }
        case .i16x8Q15MulrSatS:
            vectorBinary {
                "AOTVector(lanes: SIMD8<Int16>(clamping: ((SIMD8<Int32>(truncatingIfNeeded: \($0).i16x8s)"
                    + " &* SIMD8<Int32>(truncatingIfNeeded: \($1).i16x8s)) &+ SIMD8<Int32>(repeating: 0x4000))"
                    + " &>> SIMD8<Int32>(repeating: 15)))"
            }
        case .i32x4DotI16X8S:
            vectorBinary {
                "AOTVector(lanes: (SIMD4<Int32>(truncatingIfNeeded: \($0).i16x8s.evenHalf)"
                    + " &* SIMD4<Int32>(truncatingIfNeeded: \($1).i16x8s.evenHalf))"
                    + " &+ (SIMD4<Int32>(truncatingIfNeeded: \($0).i16x8s.oddHalf)"
                    + " &* SIMD4<Int32>(truncatingIfNeeded: \($1).i16x8s.oddHalf)))"
            }

        // MARK: Widening and narrowing
        case .i16x8ExtendLowI8X16S: vectorUnary { "AOTVector(lanes: SIMD8<Int16>(truncatingIfNeeded: \($0).i8x16s.lowHalf))" }
        case .i16x8ExtendLowI8X16U: vectorUnary { "AOTVector(lanes: SIMD8<UInt16>(truncatingIfNeeded: \($0).i8x16.lowHalf))" }
        case .i16x8ExtendHighI8X16S: vectorUnary { "AOTVector(lanes: SIMD8<Int16>(truncatingIfNeeded: \($0).i8x16s.highHalf))" }
        case .i16x8ExtendHighI8X16U: vectorUnary { "AOTVector(lanes: SIMD8<UInt16>(truncatingIfNeeded: \($0).i8x16.highHalf))" }
        case .i16x8ExtaddPairwiseI8X16S: vectorUnary { "AOTVector(lanes: SIMD8<Int16>(truncatingIfNeeded: \($0).i8x16s.evenHalf) &+ SIMD8<Int16>(truncatingIfNeeded: \($0).i8x16s.oddHalf))" }
        case .i16x8ExtaddPairwiseI8X16U: vectorUnary { "AOTVector(lanes: SIMD8<UInt16>(truncatingIfNeeded: \($0).i8x16.evenHalf) &+ SIMD8<UInt16>(truncatingIfNeeded: \($0).i8x16.oddHalf))" }
        case .i16x8ExtmulLowI8X16S: vectorBinary { "AOTVector(lanes: SIMD8<Int16>(truncatingIfNeeded: \($0).i8x16s.lowHalf) &* SIMD8<Int16>(truncatingIfNeeded: \($1).i8x16s.lowHalf))" }
        case .i16x8ExtmulLowI8X16U: vectorBinary { "AOTVector(lanes: SIMD8<UInt16>(truncatingIfNeeded: \($0).i8x16.lowHalf) &* SIMD8<UInt16>(truncatingIfNeeded: \($1).i8x16.lowHalf))" }
        case .i16x8ExtmulHighI8X16S: vectorBinary { "AOTVector(lanes: SIMD8<Int16>(truncatingIfNeeded: \($0).i8x16s.highHalf) &* SIMD8<Int16>(truncatingIfNeeded: \($1).i8x16s.highHalf))" }
        case .i16x8ExtmulHighI8X16U: vectorBinary { "AOTVector(lanes: SIMD8<UInt16>(truncatingIfNeeded: \($0).i8x16.highHalf) &* SIMD8<UInt16>(truncatingIfNeeded: \($1).i8x16.highHalf))" }
        case .i32x4ExtendLowI16X8S: vectorUnary { "AOTVector(lanes: SIMD4<Int32>(truncatingIfNeeded: \($0).i16x8s.lowHalf))" }
        case .i32x4ExtendLowI16X8U: vectorUnary { "AOTVector(lanes: SIMD4<UInt32>(truncatingIfNeeded: \($0).i16x8.lowHalf))" }
        case .i32x4ExtendHighI16X8S: vectorUnary { "AOTVector(lanes: SIMD4<Int32>(truncatingIfNeeded: \($0).i16x8s.highHalf))" }
        case .i32x4ExtendHighI16X8U: vectorUnary { "AOTVector(lanes: SIMD4<UInt32>(truncatingIfNeeded: \($0).i16x8.highHalf))" }
        case .i32x4ExtaddPairwiseI16X8S: vectorUnary { "AOTVector(lanes: SIMD4<Int32>(truncatingIfNeeded: \($0).i16x8s.evenHalf) &+ SIMD4<Int32>(truncatingIfNeeded: \($0).i16x8s.oddHalf))" }
        case .i32x4ExtaddPairwiseI16X8U: vectorUnary { "AOTVector(lanes: SIMD4<UInt32>(truncatingIfNeeded: \($0).i16x8.evenHalf) &+ SIMD4<UInt32>(truncatingIfNeeded: \($0).i16x8.oddHalf))" }
        case .i32x4ExtmulLowI16X8S: vectorBinary { "AOTVector(lanes: SIMD4<Int32>(truncatingIfNeeded: \($0).i16x8s.lowHalf) &* SIMD4<Int32>(truncatingIfNeeded: \($1).i16x8s.lowHalf))" }
        case .i32x4ExtmulLowI16X8U: vectorBinary { "AOTVector(lanes: SIMD4<UInt32>(truncatingIfNeeded: \($0).i16x8.lowHalf) &* SIMD4<UInt32>(truncatingIfNeeded: \($1).i16x8.lowHalf))" }
        case .i32x4ExtmulHighI16X8S: vectorBinary { "AOTVector(lanes: SIMD4<Int32>(truncatingIfNeeded: \($0).i16x8s.highHalf) &* SIMD4<Int32>(truncatingIfNeeded: \($1).i16x8s.highHalf))" }
        case .i32x4ExtmulHighI16X8U: vectorBinary { "AOTVector(lanes: SIMD4<UInt32>(truncatingIfNeeded: \($0).i16x8.highHalf) &* SIMD4<UInt32>(truncatingIfNeeded: \($1).i16x8.highHalf))" }
        case .i64x2ExtendLowI32X4S: vectorUnary { "AOTVector(lanes: SIMD2<Int64>(truncatingIfNeeded: \($0).i32x4s.lowHalf))" }
        case .i64x2ExtendLowI32X4U: vectorUnary { "AOTVector(lanes: SIMD2<UInt64>(truncatingIfNeeded: \($0).i32x4.lowHalf))" }
        case .i64x2ExtendHighI32X4S: vectorUnary { "AOTVector(lanes: SIMD2<Int64>(truncatingIfNeeded: \($0).i32x4s.highHalf))" }
        case .i64x2ExtendHighI32X4U: vectorUnary { "AOTVector(lanes: SIMD2<UInt64>(truncatingIfNeeded: \($0).i32x4.highHalf))" }
        case .i64x2ExtmulLowI32X4S: vectorBinary { "AOTVector(lanes: SIMD2<Int64>(truncatingIfNeeded: \($0).i32x4s.lowHalf) &* SIMD2<Int64>(truncatingIfNeeded: \($1).i32x4s.lowHalf))" }
        case .i64x2ExtmulLowI32X4U: vectorBinary { "AOTVector(lanes: SIMD2<UInt64>(truncatingIfNeeded: \($0).i32x4.lowHalf) &* SIMD2<UInt64>(truncatingIfNeeded: \($1).i32x4.lowHalf))" }
        case .i64x2ExtmulHighI32X4S: vectorBinary { "AOTVector(lanes: SIMD2<Int64>(truncatingIfNeeded: \($0).i32x4s.highHalf) &* SIMD2<Int64>(truncatingIfNeeded: \($1).i32x4s.highHalf))" }
        case .i64x2ExtmulHighI32X4U: vectorBinary { "AOTVector(lanes: SIMD2<UInt64>(truncatingIfNeeded: \($0).i32x4.highHalf) &* SIMD2<UInt64>(truncatingIfNeeded: \($1).i32x4.highHalf))" }
        case .i8x16NarrowI16X8S: vectorBinary { "AOTVector(lanes: SIMD16<Int8>(lowHalf: SIMD8<Int8>(clamping: \($0).i16x8s), highHalf: SIMD8<Int8>(clamping: \($1).i16x8s)))" }
        case .i8x16NarrowI16X8U: vectorBinary { "AOTVector(lanes: SIMD16<UInt8>(lowHalf: SIMD8<UInt8>(clamping: \($0).i16x8s), highHalf: SIMD8<UInt8>(clamping: \($1).i16x8s)))" }
        case .i16x8NarrowI32X4S: vectorBinary { "AOTVector(lanes: SIMD8<Int16>(lowHalf: SIMD4<Int16>(clamping: \($0).i32x4s), highHalf: SIMD4<Int16>(clamping: \($1).i32x4s)))" }
        case .i16x8NarrowI32X4U: vectorBinary { "AOTVector(lanes: SIMD8<UInt16>(lowHalf: SIMD4<UInt16>(clamping: \($0).i32x4s), highHalf: SIMD4<UInt16>(clamping: \($1).i32x4s)))" }

        // MARK: Shifts
        case .i8x16Shl: vectorShift("i8x16", "SIMD16<UInt8>", "UInt8", 7, "&<<")
        case .i8x16ShrU: vectorShift("i8x16", "SIMD16<UInt8>", "UInt8", 7, "&>>")
        case .i8x16ShrS: vectorShift("i8x16s", "SIMD16<Int8>", "Int8", 7, "&>>")
        case .i16x8Shl: vectorShift("i16x8", "SIMD8<UInt16>", "UInt16", 15, "&<<")
        case .i16x8ShrU: vectorShift("i16x8", "SIMD8<UInt16>", "UInt16", 15, "&>>")
        case .i16x8ShrS: vectorShift("i16x8s", "SIMD8<Int16>", "Int16", 15, "&>>")
        case .i32x4Shl: vectorShift("i32x4", "SIMD4<UInt32>", "UInt32", 31, "&<<")
        case .i32x4ShrU: vectorShift("i32x4", "SIMD4<UInt32>", "UInt32", 31, "&>>")
        case .i32x4ShrS: vectorShift("i32x4s", "SIMD4<Int32>", "Int32", 31, "&>>")
        case .i64x2Shl: vectorShift("i64x2", "SIMD2<UInt64>", "UInt64", 63, "&<<")
        case .i64x2ShrU: vectorShift("i64x2", "SIMD2<UInt64>", "UInt64", 63, "&>>")
        case .i64x2ShrS: vectorShift("i64x2s", "SIMD2<Int64>", "Int64", 63, "&>>")

        // MARK: Reductions
        case .i8x16AllTrue: vectorTest(.i32) { "AOTVector.allTrue(\($0).i8x16)" }
        case .i8x16Bitmask: vectorTest(.i32) { "AOTVector.bitmask(\($0).i8x16s)" }
        case .i16x8AllTrue: vectorTest(.i32) { "AOTVector.allTrue(\($0).i16x8)" }
        case .i16x8Bitmask: vectorTest(.i32) { "AOTVector.bitmask(\($0).i16x8s)" }
        case .i32x4AllTrue: vectorTest(.i32) { "AOTVector.allTrue(\($0).i32x4)" }
        case .i32x4Bitmask: vectorTest(.i32) { "AOTVector.bitmask(\($0).i32x4s)" }
        case .i64x2AllTrue: vectorTest(.i32) { "AOTVector.allTrue(\($0).i64x2)" }
        case .i64x2Bitmask: vectorTest(.i32) { "AOTVector.bitmask(\($0).i64x2s)" }

        // MARK: Floating point
        case .f32x4Add: vectorFloatBinary("f32x4", "f32x4", "+")
        case .f32x4Sub: vectorFloatBinary("f32x4", "f32x4", "-")
        case .f32x4Mul: vectorFloatBinary("f32x4", "f32x4", "*")
        case .f32x4Div: vectorFloatBinary("f32x4", "f32x4", "/")
        case .f32x4Neg: vectorUnary { "AOTVector(lanes: \($0).i32x4 ^ SIMD4<UInt32>(repeating: 0x8000_0000))" }
        case .f32x4Abs: vectorUnary { "AOTVector(lanes: \($0).i32x4 & SIMD4<UInt32>(repeating: 0x7fff_ffff))" }
        case .f32x4Sqrt: vectorUnary { "AOTVector(f32x4: \($0).f32x4.squareRoot())" }
        case .f32x4Ceil: vectorUnary { "AOTVector(f32x4: \($0).f32x4.rounded(.up))" }
        case .f32x4Floor: vectorUnary { "AOTVector(f32x4: \($0).f32x4.rounded(.down))" }
        case .f32x4Trunc: vectorUnary { "AOTVector(f32x4: \($0).f32x4.rounded(.towardZero))" }
        case .f32x4Nearest: vectorUnary { "AOTVector(f32x4: \($0).f32x4.rounded(.toNearestOrEven))" }
        case .f32x4Min: vectorBinary { "AOTVector.min(\($0).f32x4, \($1).f32x4)" }
        case .f32x4Max: vectorBinary { "AOTVector.max(\($0).f32x4, \($1).f32x4)" }
        case .f32x4Pmin: vectorBinary { "AOTVector(f32x4: \($0).f32x4.replacing(with: \($1).f32x4, where: \($1).f32x4 .< \($0).f32x4))" }
        case .f32x4Pmax: vectorBinary { "AOTVector(f32x4: \($0).f32x4.replacing(with: \($1).f32x4, where: \($0).f32x4 .< \($1).f32x4))" }
        case .f64x2Add: vectorFloatBinary("f64x2", "f64x2", "+")
        case .f64x2Sub: vectorFloatBinary("f64x2", "f64x2", "-")
        case .f64x2Mul: vectorFloatBinary("f64x2", "f64x2", "*")
        case .f64x2Div: vectorFloatBinary("f64x2", "f64x2", "/")
        case .f64x2Neg: vectorUnary { "AOTVector(lanes: \($0).i64x2 ^ SIMD2<UInt64>(repeating: 0x8000_0000_0000_0000))" }
        case .f64x2Abs: vectorUnary { "AOTVector(lanes: \($0).i64x2 & SIMD2<UInt64>(repeating: 0x7fff_ffff_ffff_ffff))" }
        case .f64x2Sqrt: vectorUnary { "AOTVector(f64x2: \($0).f64x2.squareRoot())" }
        case .f64x2Ceil: vectorUnary { "AOTVector(f64x2: \($0).f64x2.rounded(.up))" }
        case .f64x2Floor: vectorUnary { "AOTVector(f64x2: \($0).f64x2.rounded(.down))" }
        case .f64x2Trunc: vectorUnary { "AOTVector(f64x2: \($0).f64x2.rounded(.towardZero))" }
        case .f64x2Nearest: vectorUnary { "AOTVector(f64x2: \($0).f64x2.rounded(.toNearestOrEven))" }
        case .f64x2Min: vectorBinary { "AOTVector.min(\($0).f64x2, \($1).f64x2)" }
        case .f64x2Max: vectorBinary { "AOTVector.max(\($0).f64x2, \($1).f64x2)" }
        case .f64x2Pmin: vectorBinary { "AOTVector(f64x2: \($0).f64x2.replacing(with: \($1).f64x2, where: \($1).f64x2 .< \($0).f64x2))" }
        case .f64x2Pmax: vectorBinary { "AOTVector(f64x2: \($0).f64x2.replacing(with: \($1).f64x2, where: \($0).f64x2 .< \($1).f64x2))" }

        // MARK: Conversions
        case .f32x4ConvertI32X4S: vectorUnary { "AOTVector(f32x4: SIMD4<Float>(\($0).i32x4s))" }
        case .f32x4ConvertI32X4U: vectorUnary { "AOTVector(f32x4: SIMD4<Float>(\($0).i32x4))" }
        case .f64x2ConvertLowI32X4S: vectorUnary { "AOTVector(f64x2: SIMD2<Double>(\($0).i32x4s.lowHalf))" }
        case .f64x2ConvertLowI32X4U: vectorUnary { "AOTVector(f64x2: SIMD2<Double>(\($0).i32x4.lowHalf))" }
        case .f64x2PromoteLowF32X4: vectorUnary { "AOTVector(f64x2: SIMD2<Double>(\($0).f32x4.lowHalf))" }
        case .f32x4DemoteF64X2Zero:
            vectorUnary {
                "AOTVector(f32x4: SIMD4<Float>(lowHalf: SIMD2<Float>(\($0).f64x2), highHalf: SIMD2<Float>.zero))"
            }
        case .i32x4TruncSatF32X4S: vectorUnary { "AOTVector.truncSatS(\($0).f32x4)" }
        case .i32x4TruncSatF32X4U: vectorUnary { "AOTVector.truncSatU(\($0).f32x4)" }
        case .i32x4TruncSatF64X2SZero: vectorUnary { "AOTVector.truncSatSZero(\($0).f64x2)" }
        case .i32x4TruncSatF64X2UZero: vectorUnary { "AOTVector.truncSatUZero(\($0).f64x2)" }
        default:
            throw UnsupportedFeature("SIMD instruction \(simd)")
        }
    }

    // MARK: - Lanes

    mutating func emitSimdLane(_ instruction: Instruction.SimdLane, lane: UInt8) throws(UnsupportedFeature) {
        switch instruction {
        case .i8x16ExtractLaneS: vectorTest(.i32) { "UInt32(bitPattern: Int32(\($0).i8x16s[\(lane)]))" }
        case .i8x16ExtractLaneU: vectorTest(.i32) { "UInt32(\($0).i8x16[\(lane)])" }
        case .i16x8ExtractLaneS: vectorTest(.i32) { "UInt32(bitPattern: Int32(\($0).i16x8s[\(lane)]))" }
        case .i16x8ExtractLaneU: vectorTest(.i32) { "UInt32(\($0).i16x8[\(lane)])" }
        case .i32x4ExtractLane: vectorTest(.i32) { "\($0).i32x4[\(lane)]" }
        case .i64x2ExtractLane: vectorTest(.i64) { "\($0).i64x2[\(lane)]" }
        case .f32x4ExtractLane: vectorTest(.f32) { "\($0).f32x4[\(lane)]" }
        case .f64x2ExtractLane: vectorTest(.f64) { "\($0).f64x2[\(lane)]" }
        case .i8x16ReplaceLane: replaceLane("i8x16", lane) { "UInt8(truncatingIfNeeded: \($0))" }
        case .i16x8ReplaceLane: replaceLane("i16x8", lane) { "UInt16(truncatingIfNeeded: \($0))" }
        case .i32x4ReplaceLane: replaceLane("i32x4", lane) { $0 }
        case .i64x2ReplaceLane: replaceLane("i64x2", lane) { $0 }
        case .f32x4ReplaceLane: replaceLane("f32x4", lane) { $0 }
        case .f64x2ReplaceLane: replaceLane("f64x2", lane) { $0 }
        }
    }

    /// `replace_lane`: the vector is below the new lane value on the stack.
    mutating func replaceLane(_ view: String, _ lane: UInt8, _ convert: (String) -> String) {
        let value = pop()
        let vector = pop()
        pushVector("AOTVector.replacingLane(\(read(vector)).\(view), \(lane), \(convert(read(value))))")
    }

    /// `i8x16.shuffle`, whose lanes are immediates: written out lane by lane, which the compiler
    /// turns back into a single shuffle.
    mutating func emitShuffle(_ lanes: V128ShuffleMask) throws(UnsupportedFeature) {
        let b = pop()
        let a = pop()
        let left = read(a)
        let right = read(b)
        let elements = lanes.lanes.map { lane in
            lane < 16 ? "\(left).i8x16[\(lane)]" : "\(right).i8x16[\(lane - 16)]"
        }
        pushVector("AOTVector(lanes: [\(elements.joined(separator: ", "))] as SIMD16<UInt8>)")
    }

    // MARK: - Memory

    /// A load of `width` bytes as `storage`, left to the guard pages where it may be, and whether
    /// the expression it returns can throw.
    mutating func vectorScalarLoad(
        _ memory: String, _ address: String, offset: UInt64, storage: String, width: UInt64
    ) -> (expression: String, throwing: Bool) {
        let access = "\(address), offset: \(offset), as: \(storage).self"
        if isGuarded(offset: offset, width: width) {
            return ("\(memory).loadGuarded(\(access))", false)
        }
        needsMemorySize = true
        return ("\(memory).load(\(access))", true)
    }

    /// The `v128` loads, reached from `emitLoad` for the kinds it does not handle itself.
    mutating func emitVectorLoad(_ load: Instruction.Load, memarg: MemArg) throws(UnsupportedFeature) {
        let m = try memory()
        // Each of these loads part of a vector and widens or repeats it.
        let widening: (storage: String, width: UInt64, build: (String) -> String)
        switch load {
        case .v128Load:
            let address = pop()
            let access = "\(read(address)), offset: \(memarg.offset)"
            if isGuarded(offset: memarg.offset, width: 16) {
                pushVector("\(m).loadVectorGuarded(\(access))")
            } else {
                needsMemorySize = true
                push(temporary(.v128, "\(m).loadVector(\(access))", throwing: true))
            }
            return
        case .v128Load8X8S:
            widening = ("UInt64", 8, { "AOTVector(lanes: SIMD8<Int16>(truncatingIfNeeded: AOTVector.half(\($0), as: SIMD8<Int8>.self)))" })
        case .v128Load8X8U:
            widening = ("UInt64", 8, { "AOTVector(lanes: SIMD8<UInt16>(truncatingIfNeeded: AOTVector.half(\($0), as: SIMD8<UInt8>.self)))" })
        case .v128Load16X4S:
            widening = ("UInt64", 8, { "AOTVector(lanes: SIMD4<Int32>(truncatingIfNeeded: AOTVector.half(\($0), as: SIMD4<Int16>.self)))" })
        case .v128Load16X4U:
            widening = ("UInt64", 8, { "AOTVector(lanes: SIMD4<UInt32>(truncatingIfNeeded: AOTVector.half(\($0), as: SIMD4<UInt16>.self)))" })
        case .v128Load32X2S:
            widening = ("UInt64", 8, { "AOTVector(lanes: SIMD2<Int64>(truncatingIfNeeded: AOTVector.half(\($0), as: SIMD2<Int32>.self)))" })
        case .v128Load32X2U:
            widening = ("UInt64", 8, { "AOTVector(lanes: SIMD2<UInt64>(truncatingIfNeeded: AOTVector.half(\($0), as: SIMD2<UInt32>.self)))" })
        case .v128Load8Splat:
            widening = ("UInt8", 1, { "AOTVector(lanes: SIMD16<UInt8>(repeating: \($0)))" })
        case .v128Load16Splat:
            widening = ("UInt16", 2, { "AOTVector(lanes: SIMD8<UInt16>(repeating: \($0)))" })
        case .v128Load32Splat:
            widening = ("UInt32", 4, { "AOTVector(lanes: SIMD4<UInt32>(repeating: \($0)))" })
        case .v128Load64Splat:
            widening = ("UInt64", 8, { "AOTVector(lanes: SIMD2<UInt64>(repeating: \($0)))" })
        case .v128Load32Zero:
            widening = ("UInt32", 4, { "AOTVector(lo: UInt64(\($0)), hi: 0)" })
        case .v128Load64Zero:
            widening = ("UInt64", 8, { "AOTVector(lo: \($0), hi: 0)" })
        default:
            throw UnsupportedFeature("load \(load)")
        }
        let address = pop()
        let (expression, throwing) = vectorScalarLoad(
            m, read(address), offset: memarg.offset, storage: widening.storage, width: widening.width)
        push(temporary(.v128, widening.build(expression), throwing: throwing))
    }

    /// The `v128` stores, reached from `emitStore` for the kinds it does not handle itself.
    mutating func emitVectorStore(_ store: Instruction.Store, memarg: MemArg) throws(UnsupportedFeature) {
        let m = try memory()
        switch store {
        case .v128Store:
            let value = pop()
            let address = pop()
            let access = "\(read(address)), offset: \(memarg.offset), \(read(value))"
            if isGuarded(offset: memarg.offset, width: 16) {
                emit("\(m).storeVectorGuarded(\(access))")
            } else {
                needsMemorySize = true
                emit("try \(m).storeVector(\(access))")
            }
        default:
            throw UnsupportedFeature("store \(store)")
        }
    }

    /// `v128.load8_lane` and `v128.store8_lane` and their wider siblings.
    mutating func emitSimdMemLane(
        _ instruction: Instruction.SimdMemLane, memarg: MemArg, lane: UInt8
    ) throws(UnsupportedFeature) {
        let m = try memory()
        let view: String
        let storage: String
        let width: UInt64
        let isLoad: Bool
        switch instruction {
        case .v128Load8Lane: (view, storage, width, isLoad) = ("i8x16", "UInt8", 1, true)
        case .v128Load16Lane: (view, storage, width, isLoad) = ("i16x8", "UInt16", 2, true)
        case .v128Load32Lane: (view, storage, width, isLoad) = ("i32x4", "UInt32", 4, true)
        case .v128Load64Lane: (view, storage, width, isLoad) = ("i64x2", "UInt64", 8, true)
        case .v128Store8Lane: (view, storage, width, isLoad) = ("i8x16", "UInt8", 1, false)
        case .v128Store16Lane: (view, storage, width, isLoad) = ("i16x8", "UInt16", 2, false)
        case .v128Store32Lane: (view, storage, width, isLoad) = ("i32x4", "UInt32", 4, false)
        case .v128Store64Lane: (view, storage, width, isLoad) = ("i64x2", "UInt64", 8, false)
        }
        // Both forms take the vector above the address.
        let vector = pop()
        let address = pop()
        if isLoad {
            let (expression, throwing) = vectorScalarLoad(
                m, read(address), offset: memarg.offset, storage: storage, width: width)
            push(
                temporary(
                    .v128,
                    "AOTVector.replacingLane(\(read(vector)).\(view), \(lane), \(expression))",
                    throwing: throwing))
        } else {
            let value = "\(read(vector)).\(view)[\(lane)]"
            let access = "\(read(address)), offset: \(memarg.offset), \(value)"
            if isGuarded(offset: memarg.offset, width: width) {
                emit("\(m).storeGuarded(\(access))")
            } else {
                needsMemorySize = true
                emit("try \(m).store(\(access))")
            }
        }
    }
}
