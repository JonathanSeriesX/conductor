import type { Metadata } from "next";

import { Doc } from "../chrome";
import { issuesUrl } from "../copy";

export const metadata: Metadata = { title: "Privacy" };

/* Every statement here was checked against the code: PrivacyInfo.xcprivacy,
   the entitlements, Cache.swift, the Keychain calls in JiraClient.swift
   and oauth/netlify/edge-functions/oauth.js. Change the
   app, change this page. */
export default function Privacy() {
  return (
    <Doc>
      <h1>Privacy</h1>
      <p className="doc-date">Updated 29 December 2026</p>

      <p className="doc-lede">
        Conductor collects nothing. It has no analytics, tracking, ads or
        third-party code.
      </p>

      <h2>On your Mac</h2>
      <p>
        Your site address, email and token are kept in the macOS Keychain.
        Issues, avatars and attachments you open are cached in the app’s
        sandbox, and issue keys and titles go into Spotlight’s index, all on
        your Mac. Removing an account deletes its Keychain entry and cached
        data.
      </p>

      <h2>Over the network</h2>
      <p>
        The app connects only to the Jira site you sign in to, straight from
        your Mac. Your Jira data is held by Atlassian or whoever runs your
        server, under their policy.
      </p>
      <p>
        The one exception is the Sign in with Atlassian button. Atlassian
        requires an app secret for it, so the sign-in code and token renewals go
        through a relay I run (conductor-auth.netlify.app) to Atlassian and
        back. The relay stores nothing, logs nothing of its own, and never
        carries your issues. API-token sign-ins never touch it.
      </p>

      <h2>This website</h2>
      <p>
        This website sets no cookies. It uses basic, privacy-preserving
        analytics that count page views, collect no personal data and do not
        track you across sites. Questions about privacy go to{" "}
        <a href={issuesUrl}>GitHub issues</a>.
      </p>
    </Doc>
  );
}
