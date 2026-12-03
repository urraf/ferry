import os

/// Diagnostics: `log stream --predicate 'subsystem == "app.ferry.mac"'`
let appLog = Logger(subsystem: "app.ferry.mac", category: "app")
