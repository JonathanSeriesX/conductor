import type { Metadata } from "next";

import { Doc } from "../chrome";

export const metadata: Metadata = {
  title: "Privacy Policy",
  description:
    "Conductor has no ads or tracking. Your Jira data stays on your Mac and with your Jira provider.",
};

export default function Privacy() {
  return (
    <Doc>
      <h1>Privacy Policy</h1>
      <p className="doc-date">Updated 30 December 2026</p>

      <p className="doc-lede">{metadata.description}</p>

      <h2>On your Mac</h2>
      <p>
        Conductor keeps your sign-in details in the macOS Keychain. It caches
        tickets, attachments and user profiles for quick access. Spotlight
        indexes ticket details, including keys and titles, so you can find
        tickets without opening Conductor.
      </p>
      <p>
        Signing out removes that account’s sign-in details, cache, drafts, saved
        filters, Bin items, reminders and notifications from this Mac. It also
        clears recent searches that included that account and older reminders
        shared by accounts on the same site. Other accounts keep their shared
        filters. Nothing changes in Jira or in files you saved separately.
      </p>

      <h2>Over the network</h2>
      <p>
        The app connects directly from your Mac to the Jira site you sign in to.
        Atlassian or whoever runs your Jira server handles your data under their
        own privacy policy.
      </p>

      <h2>Sign in with Atlassian</h2>
      <p>
        Conductor’s sign-in service for Atlassian OAuth has no database and does
        not log tokens. The service runs on Netlify; Netlify may keep request
        logs, including IP addresses and URLs, under its{" "}
        <a href="https://www.netlify.com/privacy/">privacy policy</a>.
      </p>

      <h2>This website</h2>
      <p>This website sets no cookies and uses privacy-preserving analytics.</p>
    </Doc>
  );
}
