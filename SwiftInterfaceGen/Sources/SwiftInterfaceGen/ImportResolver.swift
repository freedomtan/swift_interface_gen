import Foundation

extension SwiftInterfaceGen {
    static func tokenizeIdentifiers(_ code: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        for ch in code {
            if ch.isLetter || ch.isNumber || ch == "_" {
                current.append(ch)
            } else if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    static func resolveImports(from code: String, currentModule: String, parser: Parser) -> [String] {
        var imports = Set<String>()
        // Foundation-level modules must not import Foundation (circular dependency)
        let foundationLevel: Set<String> = ["Foundation", "Combine", "CoreFoundation", "Dispatch", "os"]
        if !foundationLevel.contains(currentModule) {
            imports.insert("Foundation")
        }
        
        for mod in parser.referencedModules {
            if mod != currentModule && mod != "Swift" && mod != "__C" && mod != "CoreAI" {
                imports.insert(mod)
            }
        }
        
        // Known-API catalog: bare C/ObjC-bridged type-name fragments that aren't tracked as a
        // real module reference anywhere else (they show up in generated code without any
        // dotted module prefix -- e.g. a bridged `CGRect` param, not `CoreGraphics.CGRect` --
        // so parser.referencedModules/discoveredNamespaces has nothing to key off). Matched
        // against actual identifiers tokenized out of the code (not the raw text), so a fragment
        // appearing only inside a comment/string/unrelated longer word can't spuriously trigger
        // an import, and the mapping itself is one declarative table instead of a growing
        // if-chain.
        let knownAPIFragments: [(fragments: [String], frameworks: [String])] = [
            (["MTL", "MPS"], ["Metal", "MetalPerformanceShaders"]),
            (["IOSurface"], ["IOSurface"]),
            (["simd_"], ["simd"]),
            (["CGImage", "CGRect", "CGSize", "CGFloat", "CGColor"], ["CoreGraphics"]),
            (["CVPixelBuffer", "CVBuffer"], ["CoreVideo"]),
            (["CMTime"], ["CoreMedia"]),
            (["CIImage"], ["CoreImage"]),
            (["MLModel"], ["CoreML"]),
            (["DispatchQueue"], ["Dispatch"]),
            (["OS_xpc_object"], ["XPC"]),
            (["NSWindow", "NSView", "NSViewController", "NSResponder", "NSMenu", "NSImage"], ["AppKit"]),
            (["AccessibilityAttributes"], ["Accessibility"]),
            (["LAContext"], ["LocalAuthentication"]),
            (["NLLanguage", "NLDistanceType"], ["NaturalLanguage"]),
            (["VNImageCropAndScaleOption", "VNRequest", "VNBarcodeSymbology", "VNDocumentObservation"], ["Vision"]),
            (["ACAccount"], ["Accounts"]),
            (["RBSAssertion", "RBS"], ["RunningBoardServices"]),
            (["AVPlayer", "AVCaptureSession", "AVCaptureDevice", "AVMetadataObject"], ["AVFoundation"]),
            (["HKWorkoutActivityType"], ["HealthKit"]),
            (["CNPostalAddress"], ["Contacts"]),
            (["PHAsset", "PHPhotoLibrary"], ["Photos"]),
            (["SCNScene"], ["SceneKit"]),
            (["SKScene"], ["SpriteKit"]),
            (["AudioComponentDescription", "AUAudioUnit"], ["AudioToolbox"]),
            (["INIntent"], ["Intents"]),
            (["CKContainerSetupInfo"], ["CloudKit"]),
            (["MTRSetupPayload", "MTRNetworkCommissioning"], ["Matter"]),
            (["SPVector3D", "SPRotation3D", "SPPose3D", "SPPoint3D", "SPProjectiveTransform3D", "SPProjectiveTransform3DFloat", "ProjectiveTransform3D", "ProjectiveTransform3DFloat", "Angle2D", "Axis3D"], ["Spatial"]),
            (["MDLAsset", "MDLMesh"], ["ModelIO"]),
            (["PKPass", "PKPayment", "PKEncryptionScheme"], ["PassKit"]),
            (["CSSearchableItemAttributeSet"], ["CoreSpotlight"]),
            (["NSEntityDescription", "NSFetchRequest", "NSManagedObjectContext", "NSPersistentContainer"], ["CoreData"]),
            (["MKMapItem", "MKCoordinateRegion", "MKMapView", "MKMapRect"], ["MapKit"]),
            (["CAMetalLayer"], ["QuartzCore"]),
            (["CTXPCServiceSubscriptionContext", "CoreTelephonyClient"], ["CoreTelephony"]),
            (["IOHID"], ["IOKit.hid"]),
            (["CLRegion", "CLLocation", "CLCircularRegion", "CLPlacemark", "CLLocationCoordinate2D"], ["CoreLocation"]),
            (["CGImagePropertyOrientation"], ["ImageIO"]),
            (["LABiometryType", "LAPolicy"], ["LocalAuthentication"]),
            (["CMHighFrequencyHeartRateData", "CMOdometerData", "CMPedometerData", "CMRecordedAccelerometerData", "CMRecordedDeviceMotion", "CMRecordedPressureData", "CMRecordedRotationRateData", "CMAcceleration"], ["CoreMotion"]),
            (["CSSearchableItem"], ["CoreSpotlight"]),
            (["CKShare", "CKContainer"], ["CloudKit"]),
        ]
        let identifiers = tokenizeIdentifiers(code)
        for mapping in knownAPIFragments {
            if identifiers.contains(where: { id in mapping.fragments.contains(where: { id.contains($0) }) }) {
                imports.formUnion(mapping.frameworks)
            }
        }

        // Same idea, but gated on the referencing module not being the module itself
        // (avoids self-imports for modules that legitimately define these dotted names),
        // and excluding identifiers declared by the current module itself (e.g. AudioToolbox's
        // own ObjC classes AVAudioChannelGroupSemantics/AVAudioSemantics must not trigger
        // `import AVFoundation`, which would transitively pull in AudioToolbox/AudioUnit.h).
        let ownTypeNames: Set<String> = currentModule.hasPrefix("_")
            ? []
            : Set(parser.modules[currentModule]?.nestedTypes.keys.map { $0 } ?? [])
        let externalIdentifiers = identifiers.filter { !ownTypeNames.contains($0) }
        let selfGuardedFragments: [(fragments: [String], framework: String)] = [
            (["Combine.", "Subscriber"], "Combine"),
            (["SwiftUI."], "SwiftUI"),
            (["AVFoundation.", "AVAudio", "AVVideo", "AVDepthData"], "AVFoundation"),
            (["CoreLocation.", "CLLocation"], "CoreLocation"),
            (["os."], "os"),
            (["UAF"], "UnifiedAssetFramework"),
        ]
        for mapping in selfGuardedFragments {
            guard currentModule != mapping.framework else { continue }
            let matched = mapping.fragments.contains { frag in
                if frag.hasSuffix(".") {
                    return code.contains(frag)
                }
                return externalIdentifiers.contains { $0.contains(frag) }
            }
            if matched {
                imports.insert(mapping.framework)
            }
        }
        
        for mod in parser.discoveredNamespaces {
            let pattern = "(?:^|[^.])\\b\(NSRegularExpression.escapedPattern(for: mod))\\."
            let hasMatch: Bool
            if let regex = try? NSRegularExpression(pattern: pattern, options: []) {
                let nsRange = NSRange(code.startIndex..<code.endIndex, in: code)
                hasMatch = regex.firstMatch(in: code, options: [], range: nsRange) != nil
            } else {
                hasMatch = code.contains("\(mod).")
            }
            
            if hasMatch && mod != currentModule {
                if mod == "__C" { continue }
                let path1 = "\(ConfigManager.sdkRoot)/System/Library/PrivateFrameworks/\(mod).framework"
                let path2 = "\(ConfigManager.sdkRoot)/System/Library/SubFrameworks/\(mod).framework"
                if FileManager.default.fileExists(atPath: path1) || FileManager.default.fileExists(atPath: path2) {
                    imports.insert(mod)
                }
            }
        }
        
        // Also detect pseudo-module references like `IntelligencePlatformLibrary_AppleInternal.Something`
        // that appear as type prefixes in the code but are not real .framework bundles.
        // These are private submodules compiled as stub frameworks by orchestrate.py.
        let pseudoModulePattern = "\\b([A-Z][A-Za-z0-9_]+_[A-Za-z][A-Za-z0-9_]*)\\."
        if let regex = try? NSRegularExpression(pattern: pseudoModulePattern, options: []) {
            let nsRange = NSRange(code.startIndex..<code.endIndex, in: code)
            let matches = regex.matches(in: code, options: [], range: nsRange)
            for m in matches {
                if let gr = Range(m.range(at: 1), in: code) {
                    let modName = String(code[gr])
                    if modName == currentModule { continue }
                    // Check if the base (before first _) is a real private framework
                    if let underIdx = modName.firstIndex(of: "_") {
                        let baseMod = String(modName[modName.startIndex..<underIdx])
                        let path1 = "\(ConfigManager.sdkRoot)/System/Library/PrivateFrameworks/\(baseMod).framework"
                        let path2 = "\(ConfigManager.sdkRoot)/System/Library/SubFrameworks/\(baseMod).framework"
                        if FileManager.default.fileExists(atPath: path1) || FileManager.default.fileExists(atPath: path2) {
                            imports.insert(modName)
                        }
                    }
                }
            }
        }

        // Substitute the umbrella module whenever one of these underlying modules would
        // otherwise be imported (see Self.implementationDetailUmbrellas' own doc comment).
        for (detail, umbrella) in Self.implementationDetailUmbrellas where imports.contains(detail) && umbrella != parser.defaultModule {
            imports.remove(detail)
            imports.insert(umbrella)
        }

        // Safety net: no path above should ever add a self-import (importing the module you're
        // currently generating is a no-op at best, and silently shadows the real underlying
        // Clang-module types the code actually needs -- e.g. CoreGraphics's own CGImage/CGRect
        // fragments trip knownAPIFragments' unguarded CoreGraphics mapping, producing a literal
        // `import CoreGraphics` inside CoreGraphics's own generated interface). Enforced once,
        // here, rather than re-auditing every fragment table above for a self-guard.
        imports.remove(currentModule)

        // Drop imports that would form a circular module dependency (e.g. `AVFAudio`
        // importing `AVFoundation` which re-exports `AVFAudio`, or `DeveloperToolsSupport`
        // importing `SwiftUI` which `@_exported import`s `DeveloperToolsSupport`).
        let escapedCurrent = NSRegularExpression.escapedPattern(for: currentModule)
        let importLineRegex = try? NSRegularExpression(pattern: #"\bimport\s+"# + escapedCurrent + #"(?:\b|\.)"#, options: [])
        func moduleImportsOrReexports(candidate: String) -> Bool {
            let fwBase = "\(ConfigManager.sdkRoot)/System/Library/Frameworks/\(candidate).framework"
            let modDir = "\(fwBase)/Modules/\(candidate).swiftmodule"
            if let files = try? FileManager.default.contentsOfDirectory(atPath: modDir) {
                for file in files where file.hasSuffix(".swiftinterface") {
                    guard let content = try? String(contentsOfFile: "\(modDir)/\(file)", encoding: .utf8) else { continue }
                    for line in content.components(separatedBy: "\n") {
                        let trimmed = line.trimmingCharacters(in: .whitespaces)
                        if trimmed.isEmpty || trimmed.hasPrefix("//") { continue }
                        guard trimmed.contains("import ") else { continue }
                        let nsLine = trimmed as NSString
                        if importLineRegex?.firstMatch(in: trimmed, options: [], range: NSRange(location: 0, length: nsLine.length)) != nil {
                            return true
                        }
                    }
                }
            }
            for tbdPath in ["\(fwBase)/\(candidate).tbd", "\(fwBase)/Versions/A/\(candidate).tbd"] {
                guard let tbd = try? String(contentsOfFile: tbdPath, encoding: .utf8) else { continue }
                if (tbd.contains("re-exports:") || tbd.contains("reexported-libraries:")) && tbd.contains("/\(currentModule).framework/") {
                    return true
                }
            }
            return false
        }
        imports = Set(imports.filter { $0 == "Foundation" || !moduleImportsOrReexports(candidate: $0) })

        return Array(imports).sorted()
    }

    static func annotateMacOSUnavailableDeclarations(_ code: String, importedModules: [String], parser: Parser) -> String {
        let unavailable = parser.getMacOSUnavailableExternalTypes(forModules: importedModules)
        guard !unavailable.isEmpty else { return code }
        let declPrefixes = [
            "public ", "open ", "final ", "required ", "nonisolated ",
            "extension ", "case ", "indirect case ", "@objc", "@_fixed_layout",
            "class ", "func ", "var ", "let ", "init", "subscript"
        ]
        var localUnavailable = Set<String>()
        var currentCode = code
        for _ in 0..<4 {
            let allUnavail = unavailable.union(localUnavailable)
            let escaped = allUnavail.sorted().map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
            guard let regex = try? NSRegularExpression(pattern: "(?<![A-Za-z0-9_])(?:" + escaped + ")(?![A-Za-z0-9_])", options: []) else {
                return currentCode
            }
            var out = [String]()
            let lines = currentCode.components(separatedBy: "\n")
            var braceDepth = 0
            var protocolDepth: Int? = nil
            var protocolHeaderOutIndex: Int? = nil
            var protocolHeaderIndent = ""
            var protocolAnnotatedUnavailable = false
            var protocolName: String? = nil
            var identifiableStack: [(depth: Int, insertIdx: Int, indent: String, name: String?, annotated: Bool)] = []
            var addedNewAnnotation = false
            let typeDeclNameRegex = try? NSRegularExpression(pattern: #"\b(?:struct|class|enum|actor|protocol)\s+([A-Za-z_][A-Za-z0-9_]*)\b"#, options: [])
            for line in lines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                let isProtocolHeader = trimmed.range(of: #"^(?:public\s+|open\s+)?protocol\b"#, options: .regularExpression) != nil
                let prevTrimmed = out.last?.trimmingCharacters(in: .whitespaces) ?? ""
                let alreadyUnavailable = prevTrimmed.contains("@available") && prevTrimmed.contains("macOS") && prevTrimmed.contains("unavailable")
                var annotatedHere = false
                let insideNonObjcProtocol = (protocolDepth != nil && !isProtocolHeader)
                if !insideNonObjcProtocol &&
                   !alreadyUnavailable &&
                   !trimmed.isEmpty &&
                   !trimmed.hasPrefix("//") &&
                   !trimmed.hasPrefix("import ") &&
                   !trimmed.hasPrefix("@_exported ") &&
                   declPrefixes.contains(where: { trimmed.hasPrefix($0) }) {
                    let nsLine = line as NSString
                    if regex.firstMatch(in: line, options: [], range: NSRange(location: 0, length: nsLine.length)) != nil {
                        let indent = String(line.prefix(while: { $0 == " " || $0 == "\t" }))
                        out.append("\(indent)@available(macOS, unavailable)")
                        annotatedHere = true
                        addedNewAnnotation = true
                        if braceDepth == 0,
                           let m = typeDeclNameRegex?.firstMatch(in: trimmed, options: [], range: NSRange(location: 0, length: (trimmed as NSString).length)),
                           let r = Range(m.range(at: 1), in: trimmed) {
                            localUnavailable.insert(String(trimmed[r]))
                        }
                        if (trimmed.contains(" var id:") || trimmed.contains(" var id ")) && !identifiableStack.isEmpty {
                            let topIdx = identifiableStack.count - 1
                            if !identifiableStack[topIdx].annotated && braceDepth == identifiableStack[topIdx].depth + 1 {
                                let top = identifiableStack[topIdx]
                                out.insert("\(top.indent)@available(macOS, unavailable)", at: top.insertIdx)
                                identifiableStack[topIdx].annotated = true
                                if let tName = top.name { localUnavailable.insert(tName) }
                            }
                        }
                    }
                }
                if !isProtocolHeader && trimmed.contains("Identifiable") && trimmed.contains("{") && !trimmed.hasPrefix("extension ") {
                    var insertIdx = out.count
                    while insertIdx > 0 {
                        let t = out[insertIdx - 1].trimmingCharacters(in: .whitespaces)
                        if t.hasPrefix("@") { insertIdx -= 1 } else { break }
                    }
                    let tIndent = String(line.prefix(while: { $0 == " " || $0 == "\t" }))
                    var tName: String? = nil
                    if let m = typeDeclNameRegex?.firstMatch(in: trimmed, options: [], range: NSRange(location: 0, length: (trimmed as NSString).length)),
                       let r = Range(m.range(at: 1), in: trimmed) {
                        tName = String(trimmed[r])
                    }
                    identifiableStack.append((depth: braceDepth, insertIdx: insertIdx, indent: tIndent, name: tName, annotated: alreadyUnavailable || annotatedHere))
                }
                if isProtocolHeader && protocolDepth == nil && trimmed.contains("{") {
                    protocolDepth = braceDepth
                    var insertIdx = out.count
                    while insertIdx > 0 {
                        let t = out[insertIdx - 1].trimmingCharacters(in: .whitespaces)
                        if t.hasPrefix("@") {
                            insertIdx -= 1
                        } else {
                            break
                        }
                    }
                    protocolHeaderOutIndex = insertIdx
                    protocolHeaderIndent = String(line.prefix(while: { $0 == " " || $0 == "\t" }))
                    protocolAnnotatedUnavailable = alreadyUnavailable || annotatedHere
                    if let m = typeDeclNameRegex?.firstMatch(in: trimmed, options: [], range: NSRange(location: 0, length: (trimmed as NSString).length)),
                       let r = Range(m.range(at: 1), in: trimmed) {
                        protocolName = String(trimmed[r])
                    } else {
                        protocolName = nil
                    }
                } else if insideNonObjcProtocol && !protocolAnnotatedUnavailable, let headerIdx = protocolHeaderOutIndex {
                    let nsLine = line as NSString
                    if regex.firstMatch(in: line, options: [], range: NSRange(location: 0, length: nsLine.length)) != nil {
                        out.insert("\(protocolHeaderIndent)@available(macOS, unavailable)", at: headerIdx)
                        protocolAnnotatedUnavailable = true
                        addedNewAnnotation = true
                        if let pName = protocolName {
                            localUnavailable.insert(pName)
                        }
                    }
                }
                var lineToAppend = line
                if (annotatedHere || alreadyUnavailable),
                   trimmed.hasPrefix("@"),
                   !trimmed.hasPrefix("@objc"),
                   !trimmed.hasPrefix("@nonobjc"),
                   !trimmed.hasPrefix("@MainActor"),
                   !trimmed.hasPrefix("@_"),
                   trimmed.contains(" var "),
                   !trimmed.contains("{") {
                    let indent = String(line.prefix(while: { $0 == " " || $0 == "\t" }))
                    if let spaceIdx = trimmed.firstIndex(of: " ") {
                        let rest = trimmed[trimmed.index(after: spaceIdx)...].trimmingCharacters(in: .whitespaces)
                        lineToAppend = "\(indent)\(rest) { get { fatalError() } set {} }"
                    }
                }
                out.append(lineToAppend)
                for ch in trimmed {
                    if ch == "{" { braceDepth += 1 }
                    else if ch == "}" {
                        if braceDepth > 0 { braceDepth -= 1 }
                        if let pd = protocolDepth, braceDepth <= pd {
                            protocolDepth = nil
                            protocolHeaderOutIndex = nil
                            protocolAnnotatedUnavailable = false
                            protocolName = nil
                        }
                        while let last = identifiableStack.last, braceDepth <= last.depth {
                            identifiableStack.removeLast()
                        }
                    }
                }
            }
            currentCode = out.joined(separator: "\n")
            if !addedNewAnnotation { break }
        }
        return currentCode
    }

}
