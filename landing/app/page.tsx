/* eslint-disable @next/next/no-img-element -- serve the original AVIFs directly from R2 */
import { AppStoreButton } from "./app-store";
import { Footer } from "./chrome";
import { assets, languages, screenshot, shots } from "./copy";
import { LiquidGlass } from "./liquid-glass";
import { LiquidPointer } from "./liquid-pointer";
import { Showcase } from "./showcase";

function Marquee({ items, reverse }: { items: string[]; reverse?: boolean }) {
  return (
    <div className="marquee" data-reverse={reverse || undefined}>
      <div>
        {[...items, ...items].map((item, i) => (
          <span key={i} aria-hidden={i >= items.length || undefined}>
            {item}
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
            All your Jira accounts <span>in one window</span>
          </h1>
          <AppStoreButton />
        </section>

        <Showcase />

        <section className="bento" aria-label="Features">
          <article className="tile lg t-accounts" data-glint>
            <h2>Multiple accounts</h2>
            <p>
              Stay signed in to every Jira site. See your tickets together or
              pick one account in the sidebar.
            </p>
            <img
              className="crop"
              src={screenshot("hero", false)}
              fetchPriority="high"
              width={shots.hero.width}
              height={shots.hero.height}
              loading="eager"
              alt="Issues labelled Summit and Personal in the same list"
            />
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
              <img
                className="crop"
                src={screenshot("tasks", true)}
                width={shots.tasks.width}
                height={shots.tasks.height}
                alt={shots.tasks.alt}
              />
              <img
                className="crop"
                src={screenshot("changes", true)}
                width={shots.changes.width}
                height={shots.changes.height}
                alt={shots.changes.alt}
              />
            </div>
          </article>

          <article className="tile lg t-speed" data-glint>
            <svg
              width="36"
              height="36"
              viewBox="0 0 36 36"
              aria-hidden="true"
              fill="none"
              stroke="currentColor"
              strokeWidth="2.4"
              strokeLinecap="round"
              strokeLinejoin="round"
            >
              <path d="M5 29a15 15 0 1 1 26 0H5ZM7 21h2m1-8 1.5 1.5M18 10v2m11 9h-2" />
              <path className="needle" d="M18 21l7-8" />
              <circle cx="18" cy="21" r="2" fill="currentColor" />
            </svg>
            <h2>Ready before you click</h2>
            <p>
              Conductor opens cached lists at launch. While you scan the titles,
              it loads descriptions and comments.
            </p>
          </article>

          <article className="tile lg t-search" data-glint>
            <h2>Jira in Spotlight</h2>
            <p>
              Any issue Conductor has seen is in Spotlight. Type{" "}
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
            <h2>Sprint boards</h2>
            <p>
              Drag cards between columns. Group them by assignee or parent
              issue.
            </p>
            <img
              className="crop"
              src={screenshot("board", false)}
              width={shots.board.width}
              height={shots.board.height}
              alt={shots.board.alt}
            />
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
