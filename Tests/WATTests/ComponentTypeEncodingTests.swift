#if ComponentModel
    import ComponentModel
    import Testing
    import WAT
    import WasmParser

    @Suite struct ComponentTypeEncodingTests {
        @Test func funcType() throws {
            var encoder = Encoder()
            try encoder.encode(
                ComponentFuncType(
                    params: [.init(name: "a", type: .inlined(.primitive(.u32)))],
                    result: .inlined(.primitive(.u8))))
            #expect(encoder.output == [0x40, 0x01, 0x01, 0x61, 0x79, 0x00, 0x7D])
        }

        @Test func emptyResult() throws {
            var encoder = Encoder()
            try encoder.encodeResultList(nil)
            #expect(encoder.output == [0x01, 0x00])
        }

        @Test func valueTypes() throws {
            var encoder = Encoder()
            try encoder.encode(ComponentDefValType.list(.primitive(.u8)))
            encoder.encode(ComponentValType.index(ComponentTypeIndex(3)))
            #expect(encoder.output == [0x70, 0x7D, 0x03])
        }

        @Test func sortIndex() {
            var encoder = Encoder()
            encoder.encodeSortIndex(.core(.memory), 2)
            encoder.encodeSortIndex(.func, 5)
            encoder.encode(ComponentDefSort.instance)
            #expect(encoder.output == [0x00, 0x02, 0x02, 0x01, 0x05, 0x05])
        }

        @Test func importDescriptor() {
            var encoder = Encoder()
            encoder.encode(ImportDescriptor.function(2))
            encoder.encode(ImportDescriptor.tag(1))
            #expect(encoder.output == [0x00, 0x02, 0x04, 0x00, 0x01])
        }
    }
#endif
