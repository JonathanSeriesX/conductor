export const appStoreUrl = process.env.APP_STORE_URL; // CON-203
export const repoUrl = "https://github.com/JonathanSeriesX/conductor";
export const issuesUrl = `${repoUrl}/issues`;
export const supportEmail = "me@evgenii.org";
export const apiTokenUrl =
  "https://id.atlassian.com/manage-profile/security/api-tokens";
export const assets = "https://r2.evgenii.org/conductor/3380a044b8";

export function screenshot(name: keyof typeof shots, dark: boolean) {
  return `${assets}/${name}-${dark ? "dark" : "light"}.avif`;
}

// Full Retina captures. Only the appearance changes between each pair.
export const shots = {
  hero: {
    width: 2912,
    height: 1836,
    alt: "Assigned to Me combines issues from Summit and Personal, with the selected issue and its four trail illustrations open on the right",
  },
  board: {
    width: 2960,
    height: 1536,
    alt: "Ridgeline sprint board with five columns from To Do to Done",
  },
  table: {
    width: 1912,
    height: 1890,
    alt: "An issue comparing trail distances and elevation in a table",
  },
  code: {
    width: 1912,
    height: 1986,
    alt: "A compass bug with code, subtasks and comments in a second window",
  },
  tasks: {
    width: 1980,
    height: 2304,
    alt: "An issue about offline maps with subtasks, linked issues and a work log",
  },
  changes: {
    width: 1140,
    height: 976,
    alt: "Activity history for the same issue in a separate window",
  },
};

export const languages = [
  "English",
  "العربية",
  "Deutsch",
  "Español",
  "Français",
  "हिन्दी",
  "Italiano",
  "日本語",
  "한국어",
  "Polski",
  "Português",
  "Русский",
  "Türkçe",
  "Українська",
  "简体中文",
  "繁體中文",
];
