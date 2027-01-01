// "FileSystem" trait can be turned off to support embedded platforms
#if FileSystem

    extension Parser {
        /// Initialize a new parser with the given file handle
        ///
        /// - Parameters:
        ///   - fileHandle: A platform file descriptor for the WebAssembly binary to
        ///     parse, opened for reading in binary mode. It is read from its current
        ///     offset to the end, and the caller may close it afterwards.
        ///   - features: Enabled WebAssembly features for parsing
        public init(fileHandle: CInt, features: WasmFeatureSet = .default) throws {
            self.init(bytes: try FileIO.readToEnd(fileHandle), features: features)
        }

        /// Initialize a new parser with the given file path
        ///
        /// The file is read into memory, so it may change afterwards.
        ///
        /// - Parameters:
        ///   - filePath: The file path to the WebAssembly binary file to parse
        ///   - features: Enabled WebAssembly features for parsing
        public init(filePath: String, features: WasmFeatureSet = .default) throws {
            self.init(bytes: try FileIO.readFile(path: filePath), features: features)
        }
    }

    #if ComponentModel
        extension ComponentParser {
            /// Initialize a new parser with the bytes from the current offset of the
            /// given file descriptor to the end, which the caller may close afterwards.
            package init(fileHandle: CInt, features: WasmFeatureSet = .default) throws {
                self.init(bytes: try FileIO.readToEnd(fileHandle), features: features)
            }

            /// Initialize a new parser with the given file path
            package init(filePath: String, features: WasmFeatureSet = .default) throws {
                self.init(bytes: try FileIO.readFile(path: filePath), features: features)
            }
        }
    #endif

#endif
