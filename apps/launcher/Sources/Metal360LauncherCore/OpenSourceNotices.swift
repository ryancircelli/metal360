// SPDX-License-Identifier: 0BSD

import Foundation

/// A third-party component shipped inside the app, shown in Settings > Acknowledgements.
public struct OpenSourceComponent: Equatable, Identifiable, Sendable {
    public let name: String
    public let license: String
    public let url: URL
    public var id: String { name }
}

/// Components compiled into the bundled engine libraries (checked against the shipped iOS engine binaries).
public enum OpenSourceNotices {
    public static let components: [OpenSourceComponent] = [
        ("rexglue-sdk", "BSD-3-Clause", "https://github.com/rexglue/rexglue-sdk"),
        ("Xenia", "BSD-3-Clause", "https://github.com/xenia-project/xenia"),
        ("XeniOS Metal backend", "BSD-3-Clause", "https://github.com/xenios-jp/XeniOS"),
        ("FFmpeg", "LGPL-2.1-or-later", "https://github.com/wmarti/FFmpeg"),
        ("libmspack", "LGPL-2.1", "https://www.cabextract.org.uk/libmspack/"),
        ("SDL3", "Zlib", "https://github.com/libsdl-org/SDL"),
        ("Dear ImGui", "MIT", "https://github.com/ocornut/imgui"),
        ("spdlog", "MIT", "https://github.com/gabime/spdlog"),
        ("toml++", "MIT", "https://github.com/marzer/tomlplusplus"),
        ("xxHash", "BSD-2-Clause", "https://github.com/Cyan4973/xxHash"),
        ("metal-cpp", "Apache-2.0", "https://github.com/bkaradzic/metal-cpp"),
    ].map { OpenSourceComponent(name: $0.0, license: $0.1, url: URL(string: $0.2)!) }

    public static let lgplNote = "FFmpeg and libmspack are used under the GNU Lesser General Public License 2.1. "
        + "Their complete source code, including any changes, is available at the links above."
}
