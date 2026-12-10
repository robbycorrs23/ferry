import AppKit

signal(SIGPIPE, SIG_IGN)

if ProcessInfo.processInfo.environment["FERRY_ASKPASS"] == "1" {
    AskPassBroker.runHelper()
} else {
    FerryApp.main()
}
