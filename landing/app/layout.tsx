import "./globals.css";

import { ThemeProvider } from "next-themes";
import type { Metadata } from "next";
import { Geist, Geist_Mono } from "next/font/google";
import { assets } from "./copy";

const sans = Geist({
  subsets: ["latin"],
  variable: "--font-geist",
  display: "swap",
});
const mono = Geist_Mono({
  subsets: ["latin"],
  variable: "--font-geist-mono",
  display: "swap",
});

const url = "https://conductor.evgenii.org";
const title = "Conductor — A native Jira client for macOS";
const description =
  "See tickets assigned to you across all your Jira accounts in one window. Conductor is a native Mac app for Jira Cloud, Server and Data Center.";

export const metadata: Metadata = {
  metadataBase: new URL(url),
  icons: {
    icon: `${assets}/favicon.ico`,
    apple: { url: `${assets}/apple-touch-icon.png`, sizes: "180x180" },
  },
  title: {
    default: title,
    template: "%s · Conductor",
  },
  description,
  robots: { index: true, follow: true },
  // Next fills in each page’s own title and description and resolves "./" to its path.
  openGraph: {
    siteName: "Conductor",
    locale: "en_GB",
    type: "website",
    url: "./",
  },
};

export default function RootLayout({
  children,
}: {
  children: React.ReactNode;
}) {
  return (
    <html
      suppressHydrationWarning
      lang="en"
      className={`${sans.variable} ${mono.variable}`}
    >
      <body className="font-sans antialiased">
        <ThemeProvider defaultTheme="system">
          {/* the sky every page sits on */}
          <div className="aurora" aria-hidden>
            <span />
            <span />
            <span />
            <span />
          </div>
          <div className="grain" aria-hidden />
          {children}
        </ThemeProvider>
      </body>
    </html>
  );
}
