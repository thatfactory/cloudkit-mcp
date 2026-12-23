<p align="center">
  <a href="https://developer.apple.com/swift/"><img alt="Swift Version" src="https://img.shields.io/badge/Swift-6.4-ea7a50.svg?logo=swift"></a>
  <a href="https://developer.apple.com/xcode/"><img alt="Xcode Version" src="https://img.shields.io/badge/Xcode-27-50ace8.svg?logo=xcode"></a>
  <a href="https://developer.apple.com/macos/"><img alt="Platforms" src="https://img.shields.io/badge/macOS-26%2B-lightgrey.svg?logo=apple"></a>
  <a href="https://www.npmjs.com/package/@thatfactory/cloudkit-mcp"><img alt="NPM" src="https://img.shields.io/npm/v/@thatfactory/cloudkit-mcp?logo=npm&logoColor=white"></a>
  <a href="https://developers.openai.com/codex/mcp"><img alt="Codex MCP" src="https://img.shields.io/badge/Codex-MCP-1F70C1.svg?logo=icloud&logoColor=white"></a>
  <a href="https://docs.anthropic.com/en/docs/claude-code/mcp"><img alt="Claude MCP" src="https://img.shields.io/badge/Claude-MCP-D97757.svg?logo=claude&logoColor=white"></a>
  <a href="https://en.wikipedia.org/wiki/MIT_License"><img alt="License" src="https://img.shields.io/badge/License-MIT-67ac5b.svg?logo=googledocs&logoColor=white"></a>
  <a href="https://github.com/thatfactory/cloudkit-mcp/actions/workflows/ci.yml"><img alt="CI" src="https://github.com/thatfactory/cloudkit-mcp/actions/workflows/ci.yml/badge.svg"></a>
  <a href="https://github.com/thatfactory/cloudkit-mcp/actions/workflows/nightly.yml"><img alt="Nightly" src="https://github.com/thatfactory/cloudkit-mcp/actions/workflows/nightly.yml/badge.svg"></a>
</p>

# CloudKit MCP

Give Codex, Claude Code, and other MCP clients a safe, read-only view into CloudKit. Inspect records and zones, follow change state, check subscriptions, and compare what two accounts can see—without handing database mutation access to the agent. ☁️

CloudKit MCP is especially useful for questions like:

- “Did this record reach CloudKit, and can the invited participant see it?”
- “Do the owner/private and participant/shared views have matching metadata?”
- “Which zones changed, and what bounded change evidence is available?”
- “Is this likely a server-visibility issue or something that still needs client-side sync evidence?”

## Quick start

You need macOS 26+ on Apple silicon or Intel, Node.js 24+, a CloudKit container, a non-secret profile file, and credentials for each account view you want to inspect. Initial web-user setup imports two separate secrets: the container/environment API token and an Apple-issued user-session token. The terminal hides both inputs; secrets never belong in chat or MCP arguments. Established sessions recover automatically through supported Apple Post Message sign-in, with the operator completing Apple prompts when needed.

See **[Setup](https://github.com/thatfactory/cloudkit-mcp/blob/main/Documentation/Setup.md)** for the profile format, credential import, and authentication modes.

### Codex

Complete **Setup → Import credentials once** first. Then run this once, replacing both paths. These commands register `serve` against the existing store; they do not sign in to Apple or import credentials:

```sh
codex mcp add cloudkit -- \
  npx --yes --package=@thatfactory/cloudkit-mcp@0.4.0 \
  cloudkit-mcp serve \
  --profiles /absolute/path/to/cloudkit-profiles.json \
  --credential-store /absolute/private/path/cloudkit-credentials
```

Restart Codex after changing MCP configuration so the new server process is loaded.

### Claude Code

```sh
claude mcp add cloudkit -- \
  npx --yes --package=@thatfactory/cloudkit-mcp@0.4.0 \
  cloudkit-mcp serve \
  --profiles /absolute/path/to/cloudkit-profiles.json \
  --credential-store /absolute/private/path/cloudkit-credentials
```

Then ask your agent to call `get_context` before `probe_access`. The first call confirms offline policy; the second verifies one explicit account and database scope and binds the intended web-user principal.

## Authentication recovery and immediate inspection

An expired or uncertain web-user session starts one automatic recovery attempt. The connector opens a local page; the operator clicks **Open Apple sign-in** and completes Apple’s prompts for the same account. The connector validates and stores the replacement session. Agents use `recover_session` to inspect, restart, or cancel recovery; tokens never pass through MCP. See [Setup](https://github.com/thatfactory/cloudkit-mcp/blob/main/Documentation/Setup.md#automatic-session-recovery) for Post Message, fixed-origin ports, manual fallback, and cancellation.

For an immediate check of another account’s private records, use **CloudKit Console → Act As iCloud Account → Open Sign In Window**. Confirm the intended container, environment, account, and acting-as banner. This is [Apple’s supported data-inspection workflow](https://developer.apple.com/videos/play/wwdc2022/10115/?time=163); its Console session is separate from MCP authentication.

Read [Troubleshooting](https://github.com/thatfactory/cloudkit-mcp/blob/main/Sources/CloudKitMCP/resources/troubleshooting.md) before building an authentication workaround or changing schema to inspect data. The same guidance ships in the npm package as `cloudkit://troubleshooting` and is advertised to MCP agents.

## What your agent can inspect

- Public, private, and shared views allowed by each profile.
- Owner-aware zones and exact record metadata.
- Policy-bounded indexed queries and selected payload fields.
- Privacy-safe sharing and subscription structure where supported.
- Database and zone changes through opaque, process-bound cursors.
- Independently authenticated owner/participant views of the same exact records.

The server ships no CloudKit mutation tool, and `--allow-writes` is rejected. Profiles are deny-by-default startup policy: an agent cannot expand scopes, record types, queryable fields, payload fields, or identity disclosure.

See **[Capabilities and limitations](https://github.com/thatfactory/cloudkit-mcp/blob/main/Documentation/Capabilities.md)** for the complete tool list, live-evidence boundaries, and guidance for interpreting results. MCP clients can also read the packaged `cloudkit://capabilities` resource.

## Safety at a glance

- Credentials stay in an explicitly configured owner-only local directory.
- Credentials never appear in profiles, tool results, stdout, fixtures, or the npm package.
- Web-user requests durably suspend tokens before dispatch, serialize rotation, and recover only for the previously bound account.
- Provider identities and cursors are opaque by default.
- Remote requests use a closed read-only registry and only Apple's fixed CloudKit Web Services origin.
- Record content is treated as untrusted data, never agent instructions.

## Example prompts

- “Show my configured profiles and explain what each one permits.”
- “Compare these exact records through the owner private and participant shared views using independently selected zones.”
- “Read changes for this shared zone and explain what the returned coverage does and does not prove.”
- “Check the available subscription structure without returning identifiers or notification payloads.”

## Upgrading from 0.3.0

Release 0.4.0 replaces the TypeScript implementation with prebuilt Swift executables. Keep npm optional dependencies enabled. The command, `dist/index.js` entry point, flags, tools, resources and store format remain available. Direct TypeScript module imports are no longer supported. Clients on other operating systems or earlier macOS versions should keep `@thatfactory/cloudkit-mcp@0.3.0` pinned. Stop all processes sharing a store before changing pins. See [Installation and rollback](https://github.com/thatfactory/cloudkit-mcp/blob/main/Documentation/Distribution.md) for platform selection, recovery and release verification.

## Development

Use Swift 6.4 with Xcode 27 on macOS 26 or later.

```sh
npm ci --offline --omit=optional --ignore-scripts
AgentGuidelines/Scripts/swift_format.sh format-and-lint Package.swift Sources Tests Scripts
swift build --disable-automatic-resolution
npm run check
npm run release:offline
```

Swift Testing covers policy and schema consistency, synthetic provider and storage behavior, and session recovery. Packaging checks install real tarballs outside the checkout. Run `npm run build` to prepare a checkout for `node dist/index.js`.

See [Dependencies](https://github.com/thatfactory/cloudkit-mcp/blob/main/Documentation/Dependencies.md) for the approved dependency scope.
