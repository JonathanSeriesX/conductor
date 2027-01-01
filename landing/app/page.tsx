/* eslint-disable @next/next/no-img-element -- serve the original AVIFs directly from R2 */
import { AppStoreButton } from "./app-store";
import { Footer } from "./chrome";
import { appStoreUrl, assets, languages } from "./copy";
import { Dock } from "./dock";
import { LiquidGlass } from "./liquid-glass";
import { LiquidPointer } from "./liquid-pointer";
import { Screenshot, Showcase, Swimlanes } from "./showcase";

function Marquee({
  items,
  reverse,
}: {
  items: typeof languages;
  reverse?: boolean;
}) {
  return (
    <div className="marquee" data-reverse={reverse || undefined}>
      <div>
        {[...items, ...items].map(({ lang, name }, i) => (
          <span
            key={i}
            lang={lang}
            aria-hidden={i >= items.length || undefined}
          >
            {name}
          </span>
        ))}
      </div>
    </div>
  );
}

export default function Home() {
  return (
    <>
      <LiquidGlass />
      <LiquidPointer />

      <main>
        <section className="hero">
          <div className="brand">
            <img src={`${assets}/icon.avif`} width={72} height={72} alt="" />
            <div>
              Conductor <span>a native Jira client for macOS</span>
            </div>
          </div>
          <p className="name-note">
            <dfn>Conductor</dfn> /kənˈdʌk.tə/{" "}
            <span>— someone whose job is to check tickets.</span>
          </p>
          <h1>
            The most elegant way to use Jira. <span>Built for your Mac.</span>
          </h1>
          <AppStoreButton href={appStoreUrl} />
        </section>

        <Showcase />

        <section className="bento" aria-label="Features">
          <article className="tile lg t-accounts" data-glint>
            <h2>Multiple accounts</h2>
            <p>Pick the accounts you want to see together in one list.</p>
            <Screenshot name="accounts" crop />
          </article>

          <article className="tile lg t-issue" data-glint>
            <div className="copy">
              <h2>What changed?</h2>
              <p>
                Open a ticket’s history beside it to see who raised the
                priority, changed the due date or reassigned it.
              </p>
            </div>
            <div className="issue-windows">
              <Screenshot name="tasks" crop />
              <Screenshot name="changes" crop />
            </div>
          </article>

          <article className="tile lg t-speed" data-glint>
            <h2>One bounce</h2>
            <p>Sub-second launches. Blisteringly fast navigation.</p>
            <Dock />
          </article>

          <article className="tile lg t-search" data-glint>
            <h2>Jira in Spotlight</h2>
            <p>
              Find a ticket in Spotlight. Type{" "}
              <span className="whitespace-nowrap">QA-14</span> or a few words of
              its title and it opens in the app.
            </p>
            <code>
              <svg
                width="16"
                height="16"
                viewBox="0 0 16 16"
                aria-hidden="true"
                fill="none"
                stroke="currentColor"
                strokeWidth="1.8"
                strokeLinecap="round"
              >
                <circle cx="7" cy="7" r="4.5" />
                <path d="m10.5 10.5 3.5 3.5" />
              </svg>
              QA-14
            </code>
          </article>

          <article className="tile lg t-native" data-glint>
            <svg
              width="40"
              height="36"
              viewBox="0 0 40 36"
              aria-hidden="true"
              fill="none"
              stroke="currentColor"
              strokeWidth="2.4"
              strokeLinecap="round"
              strokeLinejoin="round"
            >
              <rect x="2" y="2" width="36" height="25" rx="4" />
              <path d="M3 21.5h34M16 27l-1 6m9-6 1 6m-13 0h16" />
            </svg>
            <h2>Made for the Mac</h2>
            <p>
              Fully native, built with SwiftUI + AppKit.
              <br />
              No web views, no Electron.
            </p>
          </article>

          <article className="tile lg t-board" data-glint>
            <h2>Sprint swimlanes</h2>
            <p>
              Each row shows one teammate’s tickets or the work under one
              parent. Columns show status.
            </p>
            <Swimlanes />
          </article>

          <article className="tile lg t-langs" data-glint>
            <p className="num">{languages.length}</p>
            <h2>languages</h2>
            <div className="rows">
              {Array.from(
                { length: Math.ceil(languages.length / 4) },
                (_, n) => (
                  <Marquee
                    key={n}
                    items={languages.slice(4 * n, 4 * n + 4)}
                    reverse={n % 2 === 1}
                  />
                ),
              )}
            </div>
          </article>
        </section>
      </main>

      <Footer showSource />
    </>
  );
}
