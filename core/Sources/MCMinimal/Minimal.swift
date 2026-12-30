import MCWindowServer

@main
enum Minimal {
    @MainActor static func main() {
        WindowServer.run()
    }
}
