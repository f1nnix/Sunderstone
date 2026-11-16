// The app bundle's entry point; everything else is in SafireKit.
import SafireUI

@main
enum Main {
    @MainActor static func main() {
        SafireApp.run()
    }
}
