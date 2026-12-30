import MCMenu
import MCWindowServer

@main
enum MCMonadCoreApp {
    @MainActor static func main() {
        PermissionAudit.rememberLaunch()
        WindowServer.run { services in
            WorkspaceDesktop(services)
        }
    }
}
