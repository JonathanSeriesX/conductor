/* eslint-disable @next/next/no-img-element -- serve the original AVIF directly from R2 */
import Link from "next/link";

import { assets, repoUrl } from "./copy";

export function Footer({ showSource = false }: { showSource?: boolean }) {
  return (
    <footer className="foot">
      <div>
        <p>
          © 2026 Evgenii Ostrovskii.{" "}
          <span className="inline-block">
            App icon hand-drawn by Mila Zemtsova.
          </span>
        </p>
        <p>
          Jira is a trademark of Atlassian. Conductor is an independent app and
          is not affiliated with Atlassian.
        </p>
        {showSource && (
          <small>
            Don’t have $10? <a href={repoUrl}>Build it from source</a> for
            personal use, or ask your AI agent to.
          </small>
        )}
      </div>
      <nav>
        <Link href="/privacy">Privacy</Link>
        <Link href="/support">Support</Link>
      </nav>
    </footer>
  );
}

/* the shell of the privacy and support pages */
export function Doc({ children }: { children: React.ReactNode }) {
  return (
    <>
      <main className="doc glass">
        <div className="doc-body">
          <Link className="back" href="/">
            <img src={`${assets}/icon.avif`} width={256} height={256} alt="" />
            Back to Conductor
          </Link>
          {children}
        </div>
      </main>
      <Footer />
    </>
  );
}
