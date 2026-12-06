import Foundation

@Observable
final class FileWatcher {
    private var sources: [String: DispatchSourceFileSystemObject] = [:]
    private var fileDescriptors: [String: Int32] = [:]
    private var directorySources: [String: DispatchSourceFileSystemObject] = [:]
    private var fileNumbers: [String: UInt64] = [:]
    var onFileChanged: ((String) -> Void)?

    func watch(path: String) {
        let expandedPath = path.expandingTildeInPath
        guard directorySources[expandedPath] == nil else { return }

        let parent = URL(fileURLWithPath: expandedPath).deletingLastPathComponent().path
        let parentFD = open(parent, O_EVTONLY)
        guard parentFD >= 0 else { return }
        let directorySource = DispatchSource.makeFileSystemObjectSource(fileDescriptor: parentFD, eventMask: [.write, .rename, .delete], queue: .main)
        directorySource.setEventHandler { [weak self] in
            guard let self else { return }
            let number = self.fileNumber(at: expandedPath)
            if number != self.fileNumbers[expandedPath] {
                self.detachFile(at: expandedPath)
                self.attachFile(at: expandedPath)
                self.onFileChanged?(expandedPath)
            }
        }
        directorySource.setCancelHandler { close(parentFD) }
        directorySources[expandedPath] = directorySource
        directorySource.resume()
        attachFile(at: expandedPath)
    }

    private func fileNumber(at path: String) -> UInt64? {
        (try? FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    private func attachFile(at expandedPath: String) {
        guard fileDescriptors[expandedPath] == nil else { return }

        let fd = open(expandedPath, O_EVTONLY)
        guard fd >= 0 else { return }

        fileDescriptors[expandedPath] = fd
        fileNumbers[expandedPath] = fileNumber(at: expandedPath)

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete],
            queue: .main
        )

        source.setEventHandler { [weak self] in
            guard let self else { return }
            let events = self.sources[expandedPath]?.data ?? []
            if !events.intersection([.rename, .delete]).isEmpty {
                self.detachFile(at: expandedPath)
                self.attachFile(at: expandedPath)
            }
            self.onFileChanged?(expandedPath)
        }

        source.setCancelHandler {
            close(fd)
        }

        sources[expandedPath] = source
        source.resume()
    }

    func stopWatching(path: String) {
        let expandedPath = path.expandingTildeInPath
        directorySources.removeValue(forKey: expandedPath)?.cancel()
        detachFile(at: expandedPath)
    }

    private func detachFile(at expandedPath: String) {
        sources[expandedPath]?.cancel()
        sources.removeValue(forKey: expandedPath)
        fileDescriptors.removeValue(forKey: expandedPath)
        fileNumbers.removeValue(forKey: expandedPath)
    }

    func stopAll() {
        for (_, source) in sources {
            source.cancel()
        }
        sources.removeAll()
        fileDescriptors.removeAll()
        fileNumbers.removeAll()
        for source in directorySources.values { source.cancel() }
        directorySources.removeAll()
    }

    deinit {
        stopAll()
    }
}
