import type { Metadata } from "next";

import { Doc } from "../chrome";

export const metadata: Metadata = { title: "Privacy Policy" };

export default function Privacy() {
  return (
    <Doc>
      <h1>Privacy Policy</h1>
      <p className="doc-date">Updated 29 December 2026</p>

      <p className="doc-lede">
        Conductor has no ads or tracking. Your Jira data stays on your Mac and
        with your Jira provider.
      </p>

      <h2>On your Mac</h2>
      <p>
        Conductor keeps your sign-in details in the macOS Keychain. It caches
        tickets, attachments and profiles, including names, account IDs, email
        addresses and avatar links when available. These copies can stay on your
        Mac for more than 24 hours, even when the app is closed. Removing an
        account deletes its saved sign-in details and its cache.
      </p>
      <p>
        Spotlight indexes ticket details, including keys and titles, so you can
        find tickets without opening Conductor.
      </p>

      <h2>Over the network</h2>
      <p>
        Your Mac requests tickets, attachments and profiles directly from your
        Jira provider. Atlassian or whoever runs your Jira server handles your
        data under their own privacy policy.
      </p>

      <h2>Sign in with Atlassian</h2>
      <p>
        For Jira Cloud, Atlassian handles sign-in in your browser. Conductor’s
        sign-in service runs on Netlify. It uses a temporary cookie for up to
        ten minutes to match the browser session to your sign-in request. It
        exchanges authorization codes and refresh tokens with Atlassian and
        returns the tokens to your Mac.
      </p>
      <p>
        The service has no database and does not log tokens. Netlify may keep
        request logs, including IP addresses and URLs, under its{" "}
        <a href="https://www.netlify.com/privacy/">privacy policy</a>. If you
        use an API token or a personal access token, your Mac sends it directly
        to your Jira site.
      </p>

      <h2>This website</h2>
      <p>This website sets no cookies and uses privacy-preserving analytics.</p>
    </Doc>
  );
}
