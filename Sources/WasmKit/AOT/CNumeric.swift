import WasmParser
import WasmTypes

extension CFunctionEmitter {
    mutating func numeric(_ name: String, operands: Int) throws {
        let prefix = name.prefix(3)
        let operation = String(name.dropFirst(3))
        let width = prefix.hasSuffix("32") ? 32 : 64
        let floating = prefix.hasPrefix("f")
        let unsigned = "uint\(width)_t"
        let signed = "int\(width)_t"
        let rhs = pop()
        let lhs = operands == 2 ? pop() : rhs
        let comparisons = ["Eq": "==", "Ne": "!=", "Lt": "<", "Le": "<=", "Gt": ">", "Ge": ">="]
        let arithmetic = ["Add": "+", "Sub": "-", "Mul": "*", "And": "&", "Or": "|", "Xor": "^"]
        guard ["i32", "i64", "f32", "f64"].contains(prefix) else { throw AOTError("unsupported numeric operation \(name)") }

        if floating {
            let x = "wk_decode_\(prefix)(\(lhs))"
            let y = "wk_decode_\(prefix)(\(rhs))"
            let suffix = width == 32 ? "f" : ""
            let expression: String
            if let op = comparisons[operation] {
                push("\(x) \(op) \(y)")
                return
            }
            if let op = arithmetic[operation] {
                expression = "\(x) \(op) \(y)"
            } else {
                switch operation {
                case "Div": expression = "\(x) / \(y)"
                case "Neg": expression = "-\(x)"
                case "Abs": expression = "fabs\(suffix)(\(x))"
                case "Ceil", "Floor", "Trunc", "Sqrt":
                    expression = "\(operation.lowercased())\(suffix)(\(x))"
                case "Nearest": expression = "__builtin_roundeven\(suffix)(\(x))"
                case "Copysign": expression = "copysign\(suffix)(\(x), \(y))"
                case "Min", "Max": expression = "wk_\(operation.lowercased())\(width)(\(x), \(y))"
                default: throw AOTError("unsupported numeric operation \(name)")
                }
            }
            push("wk_bits\(width)(\(expression))")
            return
        }

        let x = "(\(unsigned))\(lhs)"
        let y = "(\(unsigned))\(rhs)"
        if let op = arithmetic[operation] {
            push("\(x) \(op) \(y)")
            return
        }
        let signedOp = operation.hasSuffix("S")
        let core = signedOp || operation.hasSuffix("U") ? String(operation.dropLast()) : operation
        if let op = comparisons[core] {
            let cast = signedOp ? signed : unsigned
            push("(\(cast))\(lhs) \(op) (\(cast))\(rhs)")
            return
        }
        switch operation {
        case "Clz", "Ctz", "Popcnt":
            let builtin = ["Clz": "clz", "Ctz": "ctz", "Popcnt": "popcount"][operation]!
            let call = "__builtin_\(builtin)\(width == 64 ? "ll" : "")(\(x))"
            push(operation == "Popcnt" ? call : "\(x) ? \(call) : \(width)")
        case "Shl", "ShrS", "ShrU":
            let op = operation == "Shl" ? "<<" : ">>"
            let cast = operation == "ShrS" ? "(\(signed))" : ""
            push("(\(unsigned))(\(cast)\(x) \(op) (\(y) & \(width - 1)))")
        case "Rotl", "Rotr":
            let direction = operation == "Rotl" ? "left" : "right"
            push("__builtin_rotate\(direction)\(width)(\(x), \(y))")
        case "DivS", "DivU", "RemS", "RemU":
            if continuationLayout != nil {
                usesContinuationIntegerTraps = true
                body += """
                    if (__builtin_expect(\(y) == 0, 0)) {
                        WASMKIT_TC_MUSTTAIL return ((wasmkit_tc_exec)(uintptr_t)WK_DIVIDE_BY_ZERO_HEAD)(
                            sp, pc, md, ms, ireg, freg, state);
                    }

                    """
                if operation == "DivS" {
                    body += """
                        if (__builtin_expect((\(signed))\(x) == INT\(width)_MIN && (\(signed))\(y) == -1, 0)) {
                            WASMKIT_TC_MUSTTAIL return ((wasmkit_tc_exec)(uintptr_t)WK_INTEGER_OVERFLOW_HEAD)(
                                sp, pc, md, ms, ireg, freg, state);
                        }

                        """
                }
                let cast = signedOp ? signed : unsigned
                let op = core == "Div" ? "/" : "%"
                let result = "(\(unsigned))((\(cast))\(x) \(op) (\(cast))\(y))"
                // C's signed remainder is undefined for MIN % -1. Wasm returns zero.
                push(operation == "RemS" ? "(\(signed))\(y) == -1 ? 0 : \(result)" : result)
            } else {
                push("wk_\(operation.lowercased())\(width)(ctx, \(x), \(y))")
            }
        case "Extend8S", "Extend16S", "Extend32S":
            let narrowWidth = operation.dropFirst("Extend".count).dropLast()
            push("(\(unsigned))(\(signed))(int\(narrowWidth)_t)\(lhs)")
        default: throw AOTError("unsupported numeric operation \(name)")
        }
    }

    mutating func convert(_ name: String) throws {
        let input = pop()
        let destination = name.prefix(3)
        let operation = String(name.dropFirst(3))
        let width = destination.hasSuffix("32") ? 32 : 64
        switch operation {
        case "WrapI64": push("(uint32_t)\(input)")
        case "ExtendI32S": push("(uint64_t)(int64_t)(int32_t)\(input)")
        case "ExtendI32U": push("(uint64_t)(uint32_t)\(input)")
        case "DemoteF64": push("wk_bits32((float)wk_decode_f64(\(input)))")
        case "PromoteF32": push("wk_bits64((double)wk_decode_f32(\(input)))")
        case "ReinterpretF32", "ReinterpretF64", "ReinterpretI32", "ReinterpretI64": push(input)
        case "ConvertI32S", "ConvertI32U", "ConvertI64S", "ConvertI64U":
            let sourceWidth = operation.contains("32") ? 32 : 64
            let cast = operation.hasSuffix("S") ? "int" : "uint"
            push("wk_bits\(width)((\(width == 32 ? "float" : "double"))(\(cast)\(sourceWidth)_t)\(input))")
        case "TruncF32S", "TruncF32U", "TruncF64S", "TruncF64U":
            let sourceWidth = operation.contains("32") ? 32 : 64
            let suffix = operation.hasSuffix("S") ? "s" : "u"
            push("wk_trunc\(suffix)\(width)(ctx, wk_decode_f\(sourceWidth)(\(input)))")
        default: throw AOTError("unsupported numeric conversion \(name)")
        }
    }

    mutating func load(_ op: WasmParser.Instruction.Load, _ memarg: MemArg) throws {
        let address = pop()
        let name = String(describing: op)
        let extend = name.dropFirst(7)
        let width = name.prefix(3).hasSuffix("32") ? 32 : 64
        let loadedWidth: Int
        switch extend {
        case "": loadedWidth = width
        case "8U", "8S": loadedWidth = 8
        case "16U", "16S": loadedWidth = 16
        case "32U", "32S": loadedWidth = 32
        default: throw AOTError("unsupported memory load \(op)")
        }
        guard name.hasPrefix("i32Load") || name.hasPrefix("i64Load") || name == "f32Load" || name == "f64Load",
            memarg.memory == 0
        else { throw AOTError("unsupported memory load \(op)") }
        let addressExpression = "(uint64_t)(uint32_t)\(address) + UINT64_C(\(memarg.offset))"
        if continuationLayout != nil {
            body += "{\n" + checkedContinuationAddress(addressExpression, width: loadedWidth)
            body += "uint\(loadedWidth)_t value;\n__builtin_memcpy(&value, (const uint8_t *)md + address, sizeof(value));\n"
            push(extend.hasSuffix("S") ? "(uint\(width)_t)(int\(width)_t)(int\(loadedWidth)_t)value" : "value")
            body += "}\n"
        } else {
            let load = "wk_load\(loadedWidth)(ctx, \(addressExpression))"
            push(extend.hasSuffix("S") ? "(uint\(width)_t)(int\(width)_t)(int\(loadedWidth)_t)\(load)" : load)
        }
    }

    mutating func store(_ op: WasmParser.Instruction.Store, _ memarg: MemArg) throws {
        let value = pop()
        let address = pop()
        let width: Int
        switch op {
        case .i32Store, .f32Store, .i64Store32: width = 32
        case .i64Store, .f64Store: width = 64
        case .i32Store8, .i64Store8: width = 8
        case .i32Store16, .i64Store16: width = 16
        default: throw AOTError("unsupported memory store \(op)")
        }
        guard memarg.memory == 0 else { throw AOTError("unsupported memory index \(memarg.memory)") }
        let addressExpression = "(uint64_t)(uint32_t)\(address) + UINT64_C(\(memarg.offset))"
        if continuationLayout != nil {
            body += "{\n" + checkedContinuationAddress(addressExpression, width: width)
            body += "uint\(width)_t value = (uint\(width)_t)\(value);\n"
            body += "__builtin_memcpy((uint8_t *)md + address, &value, sizeof(value));\n}\n"
        } else {
            body += "wk_store\(width)(ctx, \(addressExpression), \(value));\n"
        }
    }

    private func checkedContinuationAddress(_ expression: String, width: Int) -> String {
        // The address and offset are each at most UInt32.max.
        "uint64_t address = \(expression);\n" + continuationMemoryCheck("address + \(width / 8) > (uint64_t)ms")
    }

    func continuationMemoryCheck(_ condition: String) -> String {
        """
        if (\(condition)) {
            WASMKIT_TC_MUSTTAIL return ((wasmkit_tc_exec)wk_memory_trap)(sp, pc, md, ms, ireg, freg, state);
        }

        """
    }
}
