"use client";

/* eslint-disable @next/next/no-img-element -- Apple's official, unmodified SVG badge */
import { useState } from "react";

export function AppStoreButton({ href }: { href?: string }) {
  const [split, setSplit] = useState(false);
  const ticket = (
    <span className="ticket" data-split={split || undefined}>
      <span className="ticket-face lg" data-glint>
        <img
          src="/badges/mac-app-store.svg"
          width={203}
          height={52}
          alt={href ? "Download on the Mac App Store" : "Mac App Store"}
        />
      </span>
      <span className="ticket-stub">
        <span>$9.99</span>
      </span>
    </span>
  );

  return href ? (
    <a className="ticket-wrap" href={href} onClick={() => setSplit(true)}>
      {ticket}
    </a>
  ) : (
    <button
      type="button"
      className="ticket-wrap"
      aria-label="Tear off the $9.99 price stub"
      aria-pressed={split}
      onClick={() => setSplit(!split)}
    >
      {ticket}
    </button>
  );
}
