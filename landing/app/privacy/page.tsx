import type { Metadata } from "next";

import { Doc } from "../chrome";

export const metadata: Metadata = { title: "Privacy Policy" };

export default function Privacy() {
  return (
    <Doc>
      <h1>Privacy Policy</h1>
      <p className="doc-date">Updated 29 December 2026</p>

      <p className="doc-lede">
        Conductor collects nothing. It has no tracking, ads or third-party code.
      </p>

      <h2>On your Mac</h2>
      <p>
        Conductor keeps your sign-in details in the macOS Keychain. It caches
        copies of tickets and attachments on your Mac so they open quickly next
        time. Removing an account deletes its saved sign-in details and its
        cache.
      </p>
      <p>
        Spotlight indexes ticket details, including keys and titles, so you can
        find tickets without opening Conductor.
      </p>

      <h2>Over the network</h2>
      <p>
        The app connects directly from your Mac to the Jira site you sign in to.
        Atlassian or whoever runs your Jira server handles your data under their
        own privacy policy.
      </p>

      <h2>This website</h2>
      <p>This website sets no cookies and uses privacy-preserving analytics.</p>
    </Doc>
  );
}
