// Minimal Unix-path helpers matching the Rust std::path operations used by
// tasks (file_name, parent, file_stem, extension, join, with_file_name).

func pathFileName(_ path: String) -> String? {
    if path.isEmpty { return nil }
    var p = path
    while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
    if p == "/" { return nil }
    let name: String
    if let slash = p.lastIndex(of: "/") {
        name = String(p[p.index(after: slash)...])
    } else {
        name = p
    }
    if name.isEmpty || name == "." || name == ".." { return nil }
    return name
}

func pathParent(_ path: String) -> String? {
    if path.isEmpty { return nil }
    var p = path
    while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
    if p == "/" { return nil }
    if let slash = p.lastIndex(of: "/") {
        var parent = String(p[..<slash])
        if parent.isEmpty { return "/" }
        while parent.count > 1 && parent.hasSuffix("/") { parent.removeLast() }
        return parent
    }
    if p == "." || p == ".." { return nil }
    return ""
}

func pathFileStem(_ path: String) -> String? {
    guard let name = pathFileName(path) else { return nil }
    if let dot = name.lastIndex(of: "."), dot != name.startIndex {
        return String(name[..<dot])
    }
    return name
}

func pathExtension(_ path: String) -> String? {
    guard let name = pathFileName(path) else { return nil }
    guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return nil }
    return String(name[name.index(after: dot)...])
}

func pathJoin(_ base: String, _ child: String) -> String {
    if child.hasPrefix("/") { return child }
    if base.isEmpty { return child }
    if child.isEmpty { return base }
    if base == "/" { return "/" + child }
    if base.hasSuffix("/") { return base + child }
    return base + "/" + child
}

func pathWithFileName(_ path: String, _ name: String) -> String {
    if path == "/" { return "/" + name }
    guard let parent = pathParent(path) else { return name }
    if parent.isEmpty { return name }
    if parent == "/" { return "/" + name }
    return parent + "/" + name
}
