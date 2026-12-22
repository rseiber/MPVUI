import Foundation

/// Builds the static C libraries whose prebuilt releases stop at an older version.
enum LibraryRecipe {

    /// The name between `lib` and `.a` of the library an input builds.
    static func archive(_ id: String) throws -> String {
        guard let name = ["libfreetype": "freetype", "lcms2": "lcms2", "libass": "ass"][id]
        else { throw BuildError("No recipe for library \(id)") }

        return name
    }

    static func build(_ context: RecipeContext) throws {
        let c = context
        try c.prepareDirectories()

        let build = c.work.appendingPathComponent("build")
        let cross = try c.writeCrossFile(adding: flags(c.component))

        try c.runner.run(
            "meson",
            ["setup", build.path, c.source.path, "--cross-file", cross.path, "--wrap-mode=nodownload", "-Dauto_features=disabled"] +
                options(c.component),
            cwd: c.work,
            env: c.environment
        )
        try c.runner.run("meson", ["compile", "-C", build.path, "-j", String(c.jobs)], cwd: c.work, env: c.environment)
        try c.installWithMeson(from: build)

        let library = try "lib/lib\(archive(c.component)).a"
        try require(exists(c.prefix.appendingPathComponent(library)), "\(c.component) did not produce \(library)")
        try c.normalizePkgConfig()
    }

    private static func options(_ id: String) -> [String] {
        switch id {
        case "libfreetype":
            ["-Dzlib=system", "-Dharfbuzz=disabled"]

        case "lcms2":
            // Both plug-ins are under the GPL version 3 and must stay out of this LGPL library.
            ["-Dtests=disabled", "-Dfastfloat=false", "-Dthreaded=false"]

        default:
            // The portable C code on every target, as in MPVKit's build of libass.
            ["-Dcoretext=enabled", "-Dlibunibreak=enabled", "-Dasm=disabled"]
        }
    }

    private static func flags(_ id: String) -> [String] {
        // A styled line can place and size text past what a 32-bit number holds. Let those sums wrap.
        id == "libass" ? ["-fwrapv"] : []
    }
}
