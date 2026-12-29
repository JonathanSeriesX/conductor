import type { Metadata } from "next";

import { Doc } from "../chrome";
import { supportEmail } from "../copy";

export const metadata: Metadata = { title: "Privacy" };

/* Every statement here was checked against the code: PrivacyInfo.xcprivacy,
   the entitlements, Cache.swift, the Keychain calls in JiraClient.swift
   and oauth/netlify/edge-functions/oauth.js. Change the
   app, change this page. */
export default function Privacy() {
  return (
    <Doc>
      <h1>Privacy</h1>
      <p className="doc-date">Last updated 29 December 2026</p>

      <p className="doc-lede">
        Conductor collects no data. It has no analytics, no ads and no
        third-party code.
      </p>

      <h2>What stays on your Mac</h2>
      <ul>
        <li>
          Your sign-in details (site address, email, and API token or personal
          access token) are kept in the macOS Keychain.
        </li>
        <li>
          Issues, boards, avatars and attachments you open are cached in the
          app’s sandbox, so they open quickly next time.
        </li>
        <li>Settings and saved filters are kept in the app’s preferences.</li>
        <li>
          Removing an account in Conductor deletes its Keychain entry and its
          cached issues and profiles.
        </li>
      </ul>

      <h2>Where Conductor connects</h2>
      <ul>
        <li>
          <strong>Your Jira site.</strong> Conductor talks directly to the
          address you sign in with: Jira Cloud, or your own Jira Server or Data
          Center. Your issues never pass through a server of mine.
        </li>
        <li>
          <strong>Sign in with Atlassian.</strong> If you sign in this way
          instead of with an API token, the sign-in passes through
          conductor-auth.netlify.app, which holds the app’s Atlassian client
          secret. It forwards the sign-in code and later token refreshes to
          Atlassian and hands the result back to your Mac. It stores nothing,
          and its one cookie expires ten minutes after sign-in starts. Every
          other request goes directly from your Mac to Atlassian.
        </li>
      </ul>

      <h2>Your Jira data</h2>
      <p>
        Your issues live in Jira. Atlassian, or whoever runs your Jira server,
        handles them under their own privacy policy. Conductor can read and
        change only what your Jira account is allowed to.
      </p>

      <h2>This website</h2>
      <p>
        This site sets no cookies and runs no analytics. Netlify hosts the site
        and the sign-in service, and keeps standard request logs that include IP
        addresses. Cloudflare serves the screenshots and app icon.
      </p>

      <h2>Changes</h2>
      <p>
        If this policy changes, the new version appears on this page with a new
        date.
      </p>

      <h2>Contact</h2>
      <p>
        <a href={`mailto:${supportEmail}`}>{supportEmail}</a>
      </p>
    </Doc>
  );
}
