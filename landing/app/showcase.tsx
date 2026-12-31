"use client";

/* eslint-disable @next/next/no-img-element -- serve the original AVIFs directly */
import { type CSSProperties, useEffect, useRef, useState } from "react";
import { flushSync } from "react-dom";
import { useTheme } from "next-themes";

import { screenshot, shots } from "./copy";

const views = [
  { label: "All accounts", windows: ["hero"] },
  { label: "Board", windows: ["board"] },
  { label: "Tickets", windows: ["table", "code"] },
  { label: "Compose", windows: ["compose"] },
] as const;

// Both appearances are ready before hydration. CSS chooses the image and its matching full-size link together.
export function Screenshot({
  name,
  crop,
}: {
  name: keyof typeof shots;
  crop?: boolean;
}) {
  const { width, height, alt } = shots[name];
  return (["light", "dark"] as const).map((theme) => {
    const src = screenshot(name, theme);
    return (
      <img
        key={theme}
        className={`${crop ? "crop " : ""}shot-${name}`}
        data-appearance={theme}
        draggable={false}
        src={src}
        width={width}
        height={height}
        alt={alt}
        loading="eager"
        fetchPriority={name === "hero" ? "high" : "low"}
      />
    );
  });
}

function Switch({
  label,
  options,
  selected,
  onSelect,
  compact = false,
}: {
  label: string;
  options: string[];
  compact?: boolean;
  selected: number;
  onSelect: (index: number) => void;
}) {
  return (
    <div
      className={compact ? "tabs compact" : "tabs"}
      style={
        { "--selected": selected, "--count": options.length } as CSSProperties
      }
      role="group"
      aria-label={label}
    >
      {options.map((option, i) => (
        <button
          type="button"
          key={option}
          aria-pressed={i === selected}
          onClick={() => onSelect(i)}
        >
          {option}
        </button>
      ))}
    </div>
  );
}

function Compose() {
  const [index, setIndex] = useState(0);
  return (
    <div className="compose">
      <Screenshot name={index === 0 ? "preview" : "compose"} />
      <Switch
        compact
        label="Ticket description"
        options={["Preview", "Markdown"]}
        selected={index}
        onSelect={setIndex}
      />
    </div>
  );
}

export function Swimlanes() {
  const [index, setIndex] = useState(0);
  return (
    <>
      <Switch
        compact
        label="Group swimlanes"
        options={["By assignee", "By parent"]}
        selected={index}
        onSelect={setIndex}
      />
      <Screenshot name={index === 0 ? "lanes" : "parents"} crop />
    </>
  );
}

export function Showcase() {
  const [index, setIndex] = useState(0);
  const strip = useRef<HTMLDivElement>(null);

  useEffect(() => {
    function navigate(event: KeyboardEvent) {
      if (
        (event.key !== "ArrowLeft" && event.key !== "ArrowRight") ||
        event.defaultPrevented ||
        event.metaKey ||
        event.ctrlKey ||
        event.altKey ||
        event.shiftKey ||
        (event.target instanceof HTMLElement &&
          (event.target.isContentEditable ||
            // Leaving a slide makes it inert, which would drop this focus.
            event.target.matches("input, textarea, select, .slide button")))
      )
        return;

      const images = strip.current!.querySelectorAll(".slide:not([inert]) img");
      if (
        !Array.from(images).some((image) => {
          const { top, bottom } = image.getBoundingClientRect();
          return bottom > 0 && top < window.innerHeight;
        })
      )
        return;

      event.preventDefault();
      const step = event.key === "ArrowRight" ? 1 : -1;
      const next = (index + step + views.length) % views.length;
      setIndex(next);
      if (
        event.target instanceof HTMLElement &&
        event.target.closest(".controls .tabs")
      ) {
        event.target
          .closest(".controls .tabs")!
          .querySelectorAll("button")
          [next].focus({ preventScroll: true });
      }
    }
    window.addEventListener("keydown", navigate);
    return () => window.removeEventListener("keydown", navigate);
  }, [index]);

  return (
    <section className="stage" aria-label="Conductor screenshots">
      <div ref={strip} className="strip">
        {views.map(({ label, windows }, i) => (
          <div className="slide" key={label} inert={i !== index}>
            <div className="window">
              {windows.map((name) =>
                name === "compose" ? (
                  <Compose key={name} />
                ) : (
                  <Screenshot key={name} name={name} />
                ),
              )}
            </div>
          </div>
        ))}
      </div>
      <div className="controls">
        <Switch
          label="View"
          options={views.map(({ label }) => label)}
          selected={index}
          onSelect={setIndex}
        />
        <Appearance />
      </div>
    </section>
  );
}

export function Appearance() {
  const { resolvedTheme, setTheme } = useTheme();

  function toggle() {
    const next = resolvedTheme === "dark" ? "light" : "dark";
    if (
      !document.startViewTransition ||
      matchMedia("(prefers-reduced-motion: reduce)").matches
    ) {
      setTheme(next);
      return;
    }
    // Apply the theme before the browser captures the second frame.
    document.startViewTransition(() => flushSync(() => setTheme(next)));
  }

  return (
    <button type="button" className="appearance" onClick={toggle}>
      <span className="sr-only" data-appearance="light">
        Switch to dark mode
      </span>
      <span className="sr-only" data-appearance="dark">
        Switch to light mode
      </span>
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
        <g data-appearance="dark">
          <circle cx="12" cy="12" r="4" />
          <path d="M12 2v2m0 16v2M2 12h2m16 0h2M5 5l1.5 1.5m11 11L19 19M5 19l1.5-1.5m11-11L19 5" />
        </g>
        <path
          data-appearance="light"
          d="M20.9 13A9 9 0 0 1 11 3.1 9 9 0 1 0 20.9 13Z"
        />
      </svg>
    </button>
  );
}
