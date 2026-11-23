// The app bundle's entry point; everything else is in KonijnKit. The actions
// for Shortcuts are in ../Intents (compiled into this target).
import KonijnUI

@main
enum Main {
    @MainActor static func main() {
        // Scripted runs perform the actions in-process (`intent:` commands).
        ScriptedIntents.install()
        KonijnApp.run()
    }
}
