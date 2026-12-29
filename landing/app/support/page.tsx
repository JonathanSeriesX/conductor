import type { Metadata } from "next";

import { Doc } from "../chrome";
import { apiTokenUrl, issuesUrl, supportEmail } from "../copy";

export const metadata: Metadata = { title: "Support" };

export default function Support() {
  return (
    <Doc>
      <h1>Support</h1>

      <p className="doc-lede">
        Write to <a href={`mailto:${supportEmail}`}>{supportEmail}</a>.
      </p>
      <p>
        Found a bug? <a href={issuesUrl}>Open an issue on GitHub</a>, or email
        me the steps to reproduce it.
      </p>

      <h2>Signing in</h2>
      <ul>
        <li>
          <strong>Jira Cloud.</strong> Enter your site (yourteam.atlassian.net),
          your email and an API token.{" "}
          <a href={apiTokenUrl}>Create a token in your Atlassian account</a>.
        </li>
        <li>
          <strong>Jira Server and Data Center.</strong> Enter your server’s
          address and a personal access token. Create one in Jira under Profile,
          Personal Access Tokens.
        </li>
      </ul>

      <h2>Requirements</h2>
      <p>macOS 15 Sequoia or later.</p>
    </Doc>
  );
}
