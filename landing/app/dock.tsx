"use client";

/* eslint-disable @next/next/no-img-element -- original Dock icons */
import { assets } from "./copy";

function bounce(button: HTMLButtonElement) {
  const icon = button.querySelector("img")!;
  if (icon.getAnimations().length) return;
  const showDot = () => {
    button.dataset.running = "true";
  };
  if (matchMedia("(prefers-reduced-motion: reduce)").matches) {
    showDot();
    return;
  }
  delete button.dataset.running;
  icon.animate(
    [
      { transform: "translateY(0)", easing: "ease-out" },
      { transform: "translateY(-21px)", easing: "ease-in" },
      { transform: "translateY(0)" },
    ],
    520,
  ).onfinish = showDot;
}

export function Dock() {
  return (
    <div className="dock">
      <img src="/Notes.png" width={66} height={66} alt="" />
      <button
        type="button"
        aria-label="Play Conductor’s launch animation"
        onClick={(event) => bounce(event.currentTarget)}
      >
        <img src={assets + "/icon.avif"} width={66} height={66} alt="" />
      </button>
      <img src="/Mail.png" width={66} height={66} alt="" />
    </div>
  );
}
