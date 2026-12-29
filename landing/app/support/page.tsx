import type { Metadata } from "next";

import { Doc } from "../chrome";
import { issuesUrl } from "../copy";

export const metadata: Metadata = { title: "Support" };

export default function Support() {
  return (
    <Doc>
      <h1>Support</h1>

      <p>
        To report a bug or ask a question,{" "}
        <a href={issuesUrl}>open an issue on GitHub</a>. A bug report helps most
        when it lists the steps that trigger the bug.
      </p>

      <h2>Requirements</h2>
      <p>
        Conductor runs well on any Intel or Apple silicon Mac with macOS 15
        Sequoia, macOS 26 Tahoe or macOS 27 Golden Gate.
      </p>
    </Doc>
  );
}
