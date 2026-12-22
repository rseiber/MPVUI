import Foundation
@testable import MPVBuildCore
import Testing

struct FrameworkResourceTests {

    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    @Test(arguments: ["ios", "macos", "maccatalyst"], ["PrivacyInfo.xcprivacy", "SOURCE_NOTICES.txt"])
    func `framework resources survive platform packaging`(platform: String, name: String) throws {
        let native = try read(NativeLock.self, root.appendingPathComponent("Build/Inputs.lock.json"))
        let slice = try #require(native.apple.slices.first { $0.id == platform })
        let resources = try [
            "PrivacyInfo.xcprivacy": Data(contentsOf: root.appendingPathComponent("Build/PrivacyInfo.xcprivacy")),
            "SOURCE_NOTICES.txt": Data("Every bundled library's notice".utf8),
        ]
        let expected = try #require(resources[name])
        let directory = fm.temporaryDirectory.appendingPathComponent("framework-resource-tests-\(UUID())")
        defer { try? fm.removeItem(at: directory) }

        let framework = directory.appendingPathComponent("Libmpv.framework")
        try mkdir(framework.appendingPathComponent("Headers"))
        try mkdir(framework.appendingPathComponent("Modules"))
        try put(Data(), framework.appendingPathComponent("Libmpv"))
        let info: [String: Any] = [
            "CFBundleIdentifier": "org.mpvui.libmpv",
            "CFBundleExecutable": "Libmpv",
            "CFBundlePackageType": "FMWK",
        ]
        try put(
            PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0),
            framework.appendingPathComponent("Info.plist")
        )
        for (file, data) in resources {
            try put(data, framework.appendingPathComponent(file))
        }

        if platform == "macos" || platform == "maccatalyst" {
            try Packager.versionFramework(framework, binary: "Libmpv")
            #expect(!exists(framework.appendingPathComponent(name)))
        }

        try Packager.verifyResource(name, in: framework, slice: slice, expected: expected)
        let bundle = try #require(Bundle(url: framework))
        let resource = try #require(bundle.url(forResource: name, withExtension: nil))
        #expect(try Data(contentsOf: resource) == expected)

        try put(Data("changed".utf8), resource)
        #expect(throws: BuildError.self) { try Packager.verifyResource(name, in: framework, slice: slice, expected: expected) }

        try remove(resource)
        #expect(throws: BuildError.self) { try Packager.verifyResource(name, in: framework, slice: slice, expected: expected) }

        // A copy at the XCFramework root cannot substitute for the framework resource.
        try put(expected, directory.appendingPathComponent(name))
        #expect(throws: BuildError.self) { try Packager.verifyResource(name, in: framework, slice: slice, expected: expected) }
    }

    @Test
    func `native libraries reject undeclared disk space APIs`() throws {
        for symbol in ["_statfs", "_fstatfs", "_statvfs", "_fstatvfs", "_fstatfs$INODE64", "_statfs$INODE64"] {
            #expect(throws: BuildError.self) {
                try NativeLibrary.verifyPrivacyAPIReferences(["_mach_absolute_time", "_fstat", symbol])
            }
        }
        try NativeLibrary.verifyPrivacyAPIReferences(["_mach_absolute_time", "_fstat", "_CFURLCopyResourcePropertyForKey"])
    }
}
