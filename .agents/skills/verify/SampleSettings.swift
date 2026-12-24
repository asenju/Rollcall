import Foundation

// Settings that skip setup, follow the sample threads and save the thread list to a file.
@main enum SampleSettings {
    static func main() throws {
        var options = Preferences()
        options.showCodex = false
        options.exportThreads = true
        print(try JSONEncoder().encode(options).map { String(format:"%02x",$0) }.joined())
    }
}
