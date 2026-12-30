# Conductor

A native Mac app for Jira Cloud. Built with SwiftUI, Liquid Glass on macOS 26 Tahoe and the standard controls on Sequoia, no Electron, no web views.

Jira's own Mac app was discontinued. Conductor is what it should have become: every account signed in at once, your lists in the sidebar like mailboxes, an issue page that opens instantly, and boards you can drag cards across.

## Requirements

- macOS 15 Sequoia or later
- A Jira Cloud account and an API token from <https://id.atlassian.com/manage-profile/security/api-tokens>

Jira Server and Data Center work too: sign in with a personal access token.

To build from source, use Xcode 26.4 or later. Review and trust [SF Giant’s build plug-in](https://sfgiant.app/docs/#build-plugin) when Xcode first asks. It compiles the icons into the app.

## License

Free for personal and other non-commercial use under the [PolyForm Noncommercial License 1.0.0](LICENSE.md).

Using Conductor at work? Buy it on the Mac App Store: the purchase is your commercial license. Companies can buy copies in bulk, with an invoice, through Apple Business Manager.
