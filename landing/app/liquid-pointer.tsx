"use client";

import { useEffect } from "react";

// The glint is local to the tile. The screenshot stays still and readable.
export function LiquidPointer() {
  useEffect(() => {
    if (
      !window.matchMedia(
        "(hover: hover) and (prefers-reduced-motion: no-preference)",
      ).matches
    )
      return;
    const tiles = document.querySelectorAll<HTMLElement>("[data-glint]");
    function move(this: HTMLElement, event: PointerEvent) {
      if (event.pointerType !== "mouse") return;
      const bounds = this.getBoundingClientRect();
      this.style.setProperty("--gx", `${event.clientX - bounds.left}px`);
      this.style.setProperty("--gy", `${event.clientY - bounds.top}px`);
    }
    for (const tile of tiles) tile.addEventListener("pointermove", move);
    return () => {
      for (const tile of tiles) tile.removeEventListener("pointermove", move);
    };
  }, []);

  return null;
}
