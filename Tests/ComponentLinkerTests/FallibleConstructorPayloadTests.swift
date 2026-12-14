#if ComponentModel
    import ComponentLinker
    import Testing

    @Suite
    struct FallibleConstructorPayloadTests {

        @Test func fallibleConstructorPayload() throws {
            let source = """
                package test:pkg;
                interface i {
                  resource blob {
                    constructor(init: list<u8>) -> result<blob, u32>;
                  }
                  resource blob2 {
                    constructor(init: list<u8>) -> result<blob2>;
                  }
                  resource blob3 {
                    constructor() -> result<own<blob3>, u32>;
                  }
                  resource blob4 {
                    constructor() -> result<own<blob4>>;
                  }
                }
                world my-world { import i; }
                """
            let reference = try referencePayload(source)
            let ours = try ComponentTypeSerializer.encodeComponentType(
                context: buildContext(source), worldName: "my-world", producersVersion: "0.244.0")
            #expect(ours == reference)
        }
    }
#endif
