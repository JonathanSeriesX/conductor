"use client";

/* eslint-disable @next/next/no-img-element -- serve the original AVIFs directly from R2 */
import { useRef, useState } from "react";
import { preload } from "react-dom";

import { screenshot, shots } from "./copy";

const views = [
  { label: "All accounts", windows: ["hero"] },
  { label: "Board", windows: ["board"] },
  { label: "Issues", windows: ["table", "code"] },
  { label: "History", windows: ["tasks", "changes"] },
] as const;

export function Showcase() {
  const [index, setIndex] = useState(0);
  const [dark, setDark] = useState(false);
  const strip = useRef<HTMLDivElement>(null);
  const frame = useRef(0);

  for (const { windows } of views) {
    for (const name of windows) {
      preload(screenshot(name, false), {
        as: "image",
        fetchPriority: name === "hero" ? "high" : "auto",
      });
      preload(screenshot(name, true), { as: "image", fetchPriority: "low" });
    }
  }

  function stopSlide() {
    cancelAnimationFrame(frame.current);
    strip.current!.style.removeProperty("scroll-snap-type");
  }

  function show(i: number) {
    const row = strip.current!;
    cancelAnimationFrame(frame.current);
    const from = row.scrollLeft;
    const to = i * row.clientWidth;
    if (from === to || matchMedia("(prefers-reduced-motion: reduce)").matches) {
      row.scrollLeft = to;
      stopSlide();
      return;
    }

    // Let swipes snap natively, but give every tab change the same duration.
    row.style.scrollSnapType = "none";
    let start: number | undefined;
    function slide(now: number) {
      if (!row.isConnected) return;
      start ??= now;
      const progress = Math.min(1, (now - start) / 250);
      row.scrollLeft = to + (from - to) * (1 - progress) ** 3;
      if (progress < 1) frame.current = requestAnimationFrame(slide);
      else stopSlide();
    }
    frame.current = requestAnimationFrame(slide);
  }

  return (
    <section className="stage" aria-label="Conductor screenshots">
      <div
        ref={strip}
        className="strip"
        onPointerDown={stopSlide}
        onWheel={stopSlide}
        onScroll={({ currentTarget: row }) => {
          // Rubber-band scrolling can take Safari beyond either end.
          const visible = Math.round(row.scrollLeft / row.clientWidth);
          setIndex(Math.max(0, Math.min(visible, views.length - 1)));
        }}
      >
        {views.map(({ label, windows }, i) => (
          <div className="slide" key={label} inert={i !== index}>
            <div className="window">
              {windows.map((name) => {
                const src = screenshot(name, dark);
                const { width, height, alt } = shots[name];
                return (
                  <a
                    key={name}
                    className={`shot-${name}`}
                    href={src}
                    target="_blank"
                    rel="noopener"
                    aria-label={`Open full-size screenshot in a new tab. ${alt}`}
                  >
                    <img
                      width={width}
                      height={height}
                      alt={alt}
                      src={src}
                      loading="eager"
                      fetchPriority={i === 0 ? "high" : "auto"}
                    />
                  </a>
                );
              })}
            </div>
          </div>
        ))}
      </div>
      <div className="controls">
        <div className="tabs" role="group" aria-label="View">
          {views.map(({ label }, i) => (
            <button
              type="button"
              key={label}
              aria-pressed={i === index}
              onClick={() => show(i)}
              onKeyDown={(event) => {
                if (event.key !== "ArrowLeft" && event.key !== "ArrowRight")
                  return;
                event.preventDefault();
                const step = event.key === "ArrowRight" ? 1 : -1;
                const next = (i + step + views.length) % views.length;
                event.currentTarget
                  .parentElement!.querySelectorAll("button")
                  [next].focus({ preventScroll: true });
                show(next);
              }}
            >
              {label}
            </button>
          ))}
        </div>
        <button
          type="button"
          className="appearance"
          aria-pressed={dark}
          aria-label="Dark screenshots"
          onClick={() => setDark(!dark)}
        >
          <svg
            width="20"
            height="20"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            strokeWidth="1.8"
            strokeLinecap="round"
            strokeLinejoin="round"
            aria-hidden
          >
            {dark ? (
              <>
                <circle cx="12" cy="12" r="4" />
                <path d="M12 2v2m0 16v2M2 12h2m16 0h2M5 5l1.5 1.5m11 11L19 19M5 19l1.5-1.5m11-11L19 5" />
              </>
            ) : (
              <path d="M20.9 13A9 9 0 0 1 11 3.1 9 9 0 1 0 20.9 13Z" />
            )}
          </svg>
        </button>
      </div>
    </section>
  );
}
