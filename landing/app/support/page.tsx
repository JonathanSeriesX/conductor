import type { Metadata } from "next";

import { Doc } from "../chrome";
import { issuesUrl } from "../copy";

export const metadata: Metadata = {
  title: "Support",
  description: "Have a question or found a bug? Open an issue on GitHub.",
};

export default function Support() {
  return (
    <Doc>
      <h1>Support</h1>

      <p>
        Have a question or found a bug?{" "}
        <a href={issuesUrl}>Open an issue on GitHub</a>.
        <br />
        For bugs, include screenshots and describe what you did and what
        happened.
      </p>

      <h2>System requirements</h2>
      <p>
        Conductor hums along on Intel and Apple silicon Macs. You’ll need macOS
        15 Sequoia or later.
      </p>
    </Doc>
  );
}
