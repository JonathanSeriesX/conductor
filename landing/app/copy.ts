export const appStoreUrl = process.env.APP_STORE_URL; // CON-203
export const repoUrl = "https://github.com/JonathanSeriesX/conductor";
export const issuesUrl = `${repoUrl}/issues`;
export const assets = "https://r2.evgenii.org/conductor";

export function screenshot(name: keyof typeof shots, theme: "light" | "dark") {
  const base = "local" in shots[name] ? "/screenshots" : `${assets}/yellow`;
  return `${base}/${name}-${theme}.avif`;
}

// Full window captures. Only the appearance changes between each pair.
export const shots = {
  hero: {
    width: 2912,
    height: 1836,
    alt: "Assigned to Me combines tickets from Summit and Personal, with the selected ticket and its four trail illustrations open on the right",
  },
  board: {
    width: 2960,
    height: 1536,
    alt: "Ridgeline sprint board with five columns from To Do to Done",
  },
  compose: {
    local: true,
    width: 1280,
    height: 1110,
    alt: "Writing a new ticket in Markdown with a checklist, an assignee and two labels",
  },
  preview: {
    local: true,
    width: 1280,
    height: 1110,
    alt: "Preview of the same ticket with a formatted heading, checklist and link",
  },
  lanes: {
    local: true,
    width: 1900,
    height: 1624,
    alt: "Madeira sprint grouped by assignee, with a row of cards for each person",
  },
  parents: {
    local: true,
    width: 1900,
    height: 1624,
    alt: "The same sprint grouped by parent ticket, with rows for Coastal routes and Trail safety",
  },
  accounts: {
    local: true,
    width: 1196,
    height: 1024,
    alt: "Summit and Personal checked in the account filter, with tickets from both in one list",
  },
  table: {
    width: 1912,
    height: 1890,
    alt: "A ticket comparing trail distances and elevation in a table",
  },
  code: {
    width: 1912,
    height: 1986,
    alt: "A compass bug with code, subtasks and comments in a second window",
  },
  tasks: {
    width: 1980,
    height: 2304,
    alt: "A ticket about offline maps with subtasks, linked tickets and a work log",
  },
  changes: {
    width: 1140,
    height: 976,
    alt: "Activity history for the same ticket in a separate window",
  },
};

// Each name in its own language, with the app's language code.
export const languages = [
  { lang: "en", name: "English" },
  { lang: "ar", name: "العربية" },
  { lang: "de", name: "Deutsch" },
  { lang: "es", name: "Español" },
  { lang: "fr", name: "Français" },
  { lang: "hi", name: "हिन्दी" },
  { lang: "it", name: "Italiano" },
  { lang: "ja", name: "日本語" },
  { lang: "ko", name: "한국어" },
  { lang: "pl", name: "Polski" },
  { lang: "pt-BR", name: "Português" },
  { lang: "ru", name: "Русский" },
  { lang: "tr", name: "Türkçe" },
  { lang: "uk", name: "Українська" },
  { lang: "zh-Hans", name: "简体中文" },
  { lang: "zh-Hant", name: "繁體中文" },
];
