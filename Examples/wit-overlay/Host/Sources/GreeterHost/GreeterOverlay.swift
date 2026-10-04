import WasmKit


struct Greeter {
    let instance: WasmKit.Instance

    static func link(to imports: inout WasmKit.Imports, store: WasmKit.Store) {
    }
    internal struct Person {
        internal var name: String
        internal var age: UInt32
        internal init(name: String, age: UInt32) {
            self.name = name
            self.age = age
        }
    }
    internal enum Mood: UInt8 {
        case cheerful
        case grumpy
        var witRawValue: UInt8 {
            return rawValue
        }
    }
    func greet(who: Person, mood: Mood) throws -> String {
        let options = WasmKit.CanonicalOptions._derive(from: instance, exportName: "greet")
        let context = WasmKit.CanonicalCallContext(options: options, instance: instance)
        _ = context
        let recordName = who.name
        let recordAge = who.age
        let stringLowered = try WasmKit.CanonicalLowering.lowerString(recordName, context: context)
        let whoLowered = Value.i32(UInt32(bitPattern: Int32(bitPattern: UInt32(stringLowered.pointer))))
        let whoLowered1 = Value.i32(UInt32(bitPattern: Int32(bitPattern: UInt32(stringLowered.length))))
        let whoLowered2 = Value.i32(UInt32(bitPattern: Int32(bitPattern: UInt32(recordAge))))
        let moodLowered = Value.i32(UInt32(bitPattern: Int32(bitPattern: UInt32(mood.witRawValue))))
        guard let function = instance.exports[function: "greet"] else {
            throw WasmKit.CanonicalABIError(description: "Function \"greet\" not found in the instance")
        }
        let resultPtr = try function([whoLowered, whoLowered1, whoLowered2, moodLowered])[0].i32
        let guestPointer = UnsafeGuestRawPointer(offset: resultPtr)
        let loaded = guestPointer.advanced(by: 0).assumingMemoryBound(to: UInt32.self).read(from: context.guestMemory)
        let loaded1 = guestPointer.advanced(by: 4).assumingMemoryBound(to: UInt32.self).read(from: context.guestMemory)
        let stringLifted = UnsafeGuestBufferPointer(baseAddress: UnsafeGuestPointer<UInt8>(offset: loaded), count: loaded1).withHostPointer(in: context.guestMemory) { String(decoding: $0, as: UTF8.self) }
        return (stringLifted)
    }
    func countVowels(text: String) throws -> UInt32 {
        let options = WasmKit.CanonicalOptions._derive(from: instance, exportName: "count-vowels")
        let context = WasmKit.CanonicalCallContext(options: options, instance: instance)
        _ = context
        let stringLowered = try WasmKit.CanonicalLowering.lowerString(text, context: context)
        let textLowered = Value.i32(UInt32(bitPattern: Int32(bitPattern: UInt32(stringLowered.pointer))))
        let textLowered1 = Value.i32(UInt32(bitPattern: Int32(bitPattern: UInt32(stringLowered.length))))
        guard let function = instance.exports[function: "count-vowels"] else {
            throw WasmKit.CanonicalABIError(description: "Function \"count-vowels\" not found in the instance")
        }
        let result = try function([textLowered, textLowered1])
        let resultElement = result[0].i32
        return (UInt32(resultElement))
    }
    func oldest(people: [Person]) throws -> Optional<Person> {
        let options = WasmKit.CanonicalOptions._derive(from: instance, exportName: "oldest")
        let context = WasmKit.CanonicalCallContext(options: options, instance: instance)
        _ = context
        let storeElement: (Person, UnsafeGuestRawPointer) throws -> Void = {
            let recordName = $0.name
            let recordAge = $0.age
            let stringLowered = try WasmKit.CanonicalLowering.lowerString(recordName, context: context)
            $1.advanced(by: 0).assumingMemoryBound(to: UInt32.self).write(UInt32(Int32(bitPattern: UInt32(stringLowered.pointer))), to: context.guestMemory)
            $1.advanced(by: 4).assumingMemoryBound(to: UInt32.self).write(UInt32(Int32(bitPattern: UInt32(stringLowered.length))), to: context.guestMemory)
            $1.advanced(by: 8).assumingMemoryBound(to: UInt32.self).write(UInt32(recordAge), to: context.guestMemory)
        }
        let listLowered = try WasmKit.CanonicalLowering.lowerList(people, elementSize: 12, elementAlignment: 4, storeElement: storeElement, context: context)
        let peopleLowered = Value.i32(UInt32(bitPattern: Int32(bitPattern: UInt32(listLowered.pointer))))
        let peopleLowered1 = Value.i32(UInt32(bitPattern: Int32(bitPattern: UInt32(listLowered.length))))
        guard let function = instance.exports[function: "oldest"] else {
            throw WasmKit.CanonicalABIError(description: "Function \"oldest\" not found in the instance")
        }
        let resultPtr = try function([peopleLowered, peopleLowered1])[0].i32
        let guestPointer = UnsafeGuestRawPointer(offset: resultPtr)
        let loaded = guestPointer.advanced(by: 0).assumingMemoryBound(to: UInt8.self).read(from: context.guestMemory)
        let variantLifted: Optional<Person>
        switch loaded {
        case 0:
            variantLifted = .none
        case 1:
            let loaded1 = guestPointer.advanced(by: 4).assumingMemoryBound(to: UInt32.self).read(from: context.guestMemory)
            let loaded2 = guestPointer.advanced(by: 8).assumingMemoryBound(to: UInt32.self).read(from: context.guestMemory)
            let stringLifted = UnsafeGuestBufferPointer(baseAddress: UnsafeGuestPointer<UInt8>(offset: loaded1), count: loaded2).withHostPointer(in: context.guestMemory) { String(decoding: $0, as: UTF8.self) }
            let loaded3 = guestPointer.advanced(by: 12).assumingMemoryBound(to: UInt32.self).read(from: context.guestMemory)
            variantLifted = .some(Person(name: stringLifted, age: loaded3))
        default: fatalError("invalid variant discriminant")
        }
        return (variantLifted)
    }
}