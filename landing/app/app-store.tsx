/* eslint-disable @next/next/no-img-element -- Apple's official, unmodified SVG badge */
import { appStoreUrl } from "./copy";

export function AppStoreButton() {
  const ticket = (
    <span className="ticket lg" data-glint>
      <img
        src="/badges/mac-app-store.svg"
        width={203}
        height={52}
        alt={appStoreUrl ? "Download on the Mac App Store" : "Mac App Store"}
      />
      <span className="ticket-stub">$9.99</span>
    </span>
  );

  return appStoreUrl ? (
    <a className="ticket-wrap" href={appStoreUrl}>
      {ticket}
    </a>
  ) : (
    <div className="ticket-wrap">{ticket}</div>
  );
}
