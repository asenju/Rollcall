import Foundation

enum Deliverables {
    // Only show existing documents explicitly linked from a final answer.
    private static let types: Set<String> = [
        "pdf","txt","md","rtf","csv","tsv","docx","xlsx","pptx","pages","numbers","key",
        "png","jpg","jpeg","heic","gif","webp","tiff","mov","mp4","m4a","mp3","wav"
    ]
    private static let link = try! NSRegularExpression(
        pattern: #"\[[^\]\r\n]{0,256}\]\((<[^>\r\n]{1,2048}>|(?:[^()\r\n]|\([^()\r\n]*\)){1,2048})\)"#)

    static func links(in answer: String, folder: String) -> [URL] {
        guard folder.hasPrefix("/"), answer.contains("](") else { return [] }
        let text = String(answer.prefix(32768))
        let project = URL(fileURLWithPath:folder,isDirectory:true)
        var files = [URL]()
        for match in link.matches(in:text, range:NSRange(text.startIndex..., in:text)).prefix(32) {
            guard let range = Range(match.range(at:1),in:text) else { continue }
            let target = String(text[range]).trimmingCharacters(in:CharacterSet(charactersIn:"<> "))
            let path = target.removingPercentEncoding ?? target
            guard !path.isEmpty, !path.contains(":"), !path.contains("\\"), !path.contains("?"),
                  !path.contains("#"), !path.hasPrefix("//"), !path.contains(".."),
                  path.rangeOfCharacter(from:.controlCharacters) == nil else { continue }
            let candidate = URL(fileURLWithPath:path, isDirectory:false, relativeTo:project).absoluteURL
            guard let url = validated(candidate, folder:folder), !files.contains(url) else { continue }
            files.append(url)
            if files.count == 5 { break }
        }
        return files
    }

    // Recheck at click time. A file or parent folder can become a symlink after discovery.
    static func validated(_ file: URL, folder: String) -> URL? {
        guard folder.hasPrefix("/"), file.isFileURL, (file.host ?? "").isEmpty,
              types.contains(file.pathExtension.lowercased()) else { return nil }
        let project = URL(fileURLWithPath:folder,isDirectory:true).standardizedFileURL
        let candidate = file.standardizedFileURL
        guard project.path != "/", candidate.path.hasPrefix(project.path + "/"),
              !candidate.path.dropFirst(project.path.count + 1).split(separator:"/").contains(where:{ $0.hasPrefix(".") }) else { return nil }
        let root = project.resolvingSymlinksInPath()
        let resolved = candidate.resolvingSymlinksInPath()
        guard root.path != "/", root.path != fm.homeDirectoryForCurrentUser.path,
              resolved.path.hasPrefix(root.path + "/"),
              resolved.path.dropFirst(root.path.count) == candidate.path.dropFirst(project.path.count),
              let values = try? resolved.resourceValues(forKeys:[.isRegularFileKey,.isAliasFileKey,.isExecutableKey,.isHiddenKey,.volumeIsLocalKey]),
              values.isRegularFile == true, values.isHidden == false, values.isAliasFile == false,
              values.isExecutable == false, values.volumeIsLocal == true else { return nil }
        return candidate
    }
}
