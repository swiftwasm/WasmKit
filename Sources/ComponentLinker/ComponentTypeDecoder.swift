#if ComponentModel
    import ComponentModel
    import WasmParser

    package enum ComponentTypeDecoder {
        /// A decoded world extracted from a component-type custom section.
        package struct DecodedWorld {
            /// Fully-qualified world name (e.g. "test:world1/runner"), or the short name if the section lacks one.
            package let name: String
            /// The world's inner component type.
            package let typeDecl: ComponentTypeDecl
            /// The version in the `wit-component-encoding` section, or 0 when absent.
            package let encodingVersion: UInt32

            /// Names of the world's imports (e.g. "wasi:io/streams@0.2.0").
            package var importNames: [String] {
                typeDecl.declarations.compactMap {
                    if case .importDecl(let imp) = $0 { return imp.name }
                    return nil
                }
            }

            /// World-level export names (e.g. "run").
            package var exportNames: [String] {
                typeDecl.declarations.compactMap {
                    if case .instanceDecl(.exportDecl(let exp)) = $0 { return exp.name }
                    return nil
                }
            }
        }

        package enum Error: Swift.Error, CustomStringConvertible {
            case noComponentTypeSections
            case missingTypeSection(sectionName: String)
            case missingExportSection(sectionName: String)
            case multipleComponentTypes(sectionName: String)
            case missingInnerComponentType(sectionName: String)
            case malformedModule(WasmParserError)
            case malformedComponentType(sectionName: String, WasmParserError)
            case malformedEncodingVersion(sectionName: String, WasmParserError)

            package var description: String {
                switch self {
                case .noComponentTypeSections:
                    return "No component-type custom sections found in core module"
                case .missingTypeSection(let name):
                    return "component-type section '\(name)' has no type section"
                case .missingExportSection(let name):
                    return "component-type section '\(name)' has no export section"
                case .multipleComponentTypes(let name):
                    return "component-type section '\(name)' has multiple outer component type entries"
                case .missingInnerComponentType(let name):
                    return "component-type section '\(name)' has no inner component type declaration"
                case .malformedModule(let error):
                    return "core module is malformed: \(error)"
                case .malformedComponentType(let name, let error):
                    return "component-type section '\(name)' is malformed: \(error)"
                case .malformedEncodingVersion(let name, let error):
                    return "component-type section '\(name)' has a malformed wit-component-encoding version: \(error)"
                }
            }
        }

        /// Decodes the worlds in the `component-type` and `component-type:<name>` custom sections of `moduleBytes`.
        ///
        /// - Throws: `Error.noComponentTypeSections` when there are none.
        package static func decodeComponentTypeWorlds(from moduleBytes: [UInt8]) throws(Error) -> [DecodedWorld] {
            let componentTypeSections: [(name: String, bytes: ArraySlice<UInt8>)]
            do throws(WasmParserError) {
                componentTypeSections = try extractComponentTypeSections(from: moduleBytes)
            } catch {
                throw .malformedModule(error)
            }
            guard !componentTypeSections.isEmpty else {
                throw .noComponentTypeSections
            }

            var worlds: [DecodedWorld] = []
            for (sectionName, payload) in componentTypeSections {
                let world = try decodeComponentTypePayload(
                    sectionName: sectionName,
                    payload: payload
                )
                worlds.append(world)
            }
            return worlds
        }

        /// Returns the import and export names of `worlds`, deduplicated, in order of first occurrence.
        package static func collectWorldMetadata(
            _ worlds: [DecodedWorld]
        ) -> (importNames: [String], exportNames: [String]) {
            var imports: [String] = []
            var exports: [String] = []
            var seenImports = Set<String>()
            var seenExports = Set<String>()
            for world in worlds {
                for name in world.importNames {
                    if seenImports.insert(name).inserted { imports.append(name) }
                }
                for name in world.exportNames {
                    if seenExports.insert(name).inserted { exports.append(name) }
                }
            }
            return (importNames: imports, exportNames: exports)
        }

        /// Returns the name and payload of each `component-type` or `component-type:<name>` custom section in `moduleBytes`.
        package static func extractComponentTypeSections(
            from moduleBytes: [UInt8]
        ) throws(WasmParserError) -> [(name: String, bytes: ArraySlice<UInt8>)] {
            var parser = WasmParser.Parser(bytes: moduleBytes)
            var results: [(name: String, bytes: ArraySlice<UInt8>)] = []

            while let payload = try parser.parseNext() {
                if case .customSection(let section) = payload,
                    section.name == "component-type" || section.name.hasPrefix("component-type:")
                {
                    results.append((name: section.name, bytes: section.bytes))
                }
            }
            return results
        }

        private static let componentTypeSectionFeatures: WasmFeatureSet = .default.union([
            .componentModelAsync
        ])

        private static func decodeComponentTypePayload(
            sectionName: String,
            payload: ArraySlice<UInt8>
        ) throws(Error) -> DecodedWorld {
            var componentParser = ComponentParser(
                stream: StaticByteStreamSource(bytes: payload), features: componentTypeSectionFeatures)
            var encodingVersion: UInt32 = 0
            var innerTypeDecl: ComponentTypeDecl?
            var worldName: String?

            while let payload = try nextPayload(of: &componentParser, sectionName: sectionName) {
                switch payload {
                case .customSection(let section):
                    if section.name == "wit-component-encoding" {
                        do throws(WasmParserError) {
                            encodingVersion = try decodeLEB128(source: StaticByteStreamSource(bytes: section.bytes))
                        } catch {
                            throw .malformedEncodingVersion(sectionName: sectionName, error)
                        }
                    }

                case .typeSection(let types):
                    guard types.count >= 1 else {
                        throw .missingTypeSection(sectionName: sectionName)
                    }
                    guard case .component(let outerDecl) = types[0] else {
                        throw .missingTypeSection(sectionName: sectionName)
                    }

                    for outerItem in outerDecl.declarations {
                        switch outerItem {
                        case .instanceDecl(.type(.component(let inner))):
                            guard innerTypeDecl == nil else {
                                throw .multipleComponentTypes(sectionName: sectionName)
                            }
                            innerTypeDecl = inner
                        case .instanceDecl(.exportDecl(let exp)):
                            // The export name is the fully-qualified world name.
                            worldName = exp.name
                        default:
                            break
                        }
                    }

                case .exportSection(let exports):
                    // The top-level export carries only the short world name.
                    if worldName == nil, let first = exports.first {
                        worldName = first.name
                    }

                default:
                    break
                }
            }

            guard let innerTypeDecl else {
                throw .missingInnerComponentType(sectionName: sectionName)
            }
            guard let worldName else {
                throw .missingExportSection(sectionName: sectionName)
            }

            return DecodedWorld(
                name: worldName,
                typeDecl: innerTypeDecl,
                encodingVersion: encodingVersion
            )
        }

        private static func nextPayload(
            of parser: inout ComponentParser<StaticByteStreamSource>, sectionName: String
        ) throws(Error) -> ComponentParsingPayload? {
            do throws(WasmParserError) {
                return try parser.parseNext()
            } catch {
                throw .malformedComponentType(sectionName: sectionName, error)
            }
        }
    }

#endif
