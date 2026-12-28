#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/preflight.sh
mkdir -p .build
compile() {
    xcrun swiftc -module-cache-path "$PWD/.build/modules" -swift-version 5 -target arm64-apple-macos14.0 -D OPS_TEST "$@" -lsqlite3 -o .build/check
    .build/check
}
compile Sources/History.swift Tests/HistoryTests.swift
compile Sources/SensorProbe.swift Tests/SensorProbeChecks.swift
compile Sources/Storage.swift Tests/ProfileChecks.swift
compile Sources/Codex.swift Tests/CodexChecks.swift
compile Sources/Codex.swift Sources/GeminiStatus.swift Tests/GeminiStatusChecks.swift
compile Sources/Codex.swift Sources/Storage.swift Sources/ClaudeStatus.swift Tests/ClaudeStatusChecks.swift
connectors=(Sources/Codex.swift Sources/GeminiStatus.swift Sources/Storage.swift Sources/Connections.swift)
compile "${connectors[@]}" Tests/ConnectionChecks.swift
compile Sources/LocalChat.swift Tests/LocalChatChecks.swift
compile "${connectors[@]}" Sources/AIWindow.swift Sources/SavedQuestions.swift Sources/LocalChat.swift Tests/AskChecks.swift
xcrun swiftc -module-cache-path "$PWD/.build/modules" -swift-version 5 -target arm64-apple-macos14.0 -D OPS_TEST Sources/*.swift -lsqlite3 -o .build/Integrated
.build/Integrated --self-test
.build/Integrated --ui-test
