# Dependencies

The executable uses Swift 6.4 in Swift 6 mode on macOS 26 or later. [Package.resolved](../Package.resolved) fixes the complete dependency graph. Release verification checks the official MCP release tag and peeled commit against the selected revision. Review updated transitive dependencies and license notices before advancing the lockfile.

| Dependency | Version policy | Scope |
| --- | --- | --- |
| [Official Swift SDK for MCP](https://github.com/modelcontextprotocol/swift-sdk) | Exactly 1.0.0 | The `MCP` product implements protocol negotiation, stdio framing, cancellation, tool and resource registration in `CloudKitMCP`. Tests exercise the adapter. |
| [Apple HTTP Types](https://github.com/apple/swift-http-types) | From 1.8.0, resolved 1.9.0 | `HTTPTypes` models request and response boundaries, including synthetic tests. `HTTPTypesFoundation` connects the executable to URLSession. |
| [ThatFactory AppLogger](https://github.com/thatfactory/applogger) | From 1.1.2, resolved 1.1.2 | Privacy-safe unified logging for the executable only. |

The owner requested an official Swift SDK migration. The [shared dependency policy](../AgentGuidelines/Guidelines/Development.md#external-dependencies) covers this protocol role. Implementing protocol framing and version negotiation independently would duplicate that SDK and increase interoperability risk. The SDK license includes Apache 2.0 and legacy MIT terms. Its library links Apple System, Logging, Crypto and Yams. Yams and its bundled YAML parser use permissive MIT terms. The resolver also includes Swift ASN.1, NIO, Atomics and Collections. These are transitive dependencies, with no direct CloudKit authentication, storage or transport role. Apple packages use Apache 2.0 with Swift runtime exceptions where applicable. AppLogger is first-party MIT. Packaging collects each resolved dependency's license and notices.

The [networking policy](../AgentGuidelines/Guidelines/Networking.md) approves the two Apple HTTP products for typed native transport. The read registry and fixed HTTPS origin are repository-owned. GET streams use the typed URLSession overload. POST streams bridge to URLRequest to set the exact signed bytes because the typed streaming overload has no request-body argument. Response conversion is checked. An ephemeral session disables caches, cookies and credential storage, rejects redirects and caps time and bytes. CryptoKit provides P-256 signing, hashing and per-process aliases. An inbound loopback-only listener serves the single-use browser callback. No remote request uses that listener. The recovery page accepts only the expected popup and Apple callback origin.

Node.js 24 or later runs the distribution launcher. Only exact-version platform binaries are npm dependencies. Browser JavaScript remains limited to the packaged local recovery page. No TypeScript runtime, compiler, package lifecycle downloader or third-party CloudKit client is included.
