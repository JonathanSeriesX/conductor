"use client";

import { useState } from "react";

const accounts = ["Summit", "Personal", "Atlas"] as const;
type Account = (typeof accounts)[number];

const tickets: [Account, string, string, string][] = [
  ["Atlas", "ATL-38", "Mark the ferry crossings", "To Do"],
  ["Summit", "RID-286", "Show elevation gain on route cards", "In Review"],
  ["Personal", "FJ-87", "Pick a cover photo for Madeira", "In Progress"],
  ["Summit", "MAP-94", "Fix the scale on offline maps", "To Do"],
  ["Personal", "FJ-93", "Plan the coastal walk", "To Do"],
  ["Atlas", "ATL-41", "Add the winter timetable", "In Progress"],
  ["Summit", "RID-293", "Keep the compass aligned", "In Progress"],
  ["Personal", "FJ-96", "Share the route with Finn", "Done"],
  ["Atlas", "ATL-52", "Check island names", "In Review"],
];

export function Accounts() {
  const [selected, setSelected] = useState<Account[]>(["Summit", "Personal"]);
  const visible = tickets.filter(([a]) => selected.includes(a));
  return (
    <div className="account-demo">
      <div className="account-heading">
        Assigned to Me <span aria-live="polite">{visible.length} tickets</span>
      </div>
      <fieldset>
        <legend className="sr-only">Filter tickets by account</legend>
        {accounts.map((account) => {
          const checked = selected.includes(account);
          return (
            <label key={account} data-account={account}>
              <input
                type="checkbox"
                checked={checked}
                disabled={checked && selected.length === 1}
                onChange={() =>
                  setSelected(
                    checked
                      ? selected.filter((a) => a !== account)
                      : [...selected, account],
                  )
                }
              />
              {account}
            </label>
          );
        })}
      </fieldset>
      <ul key={selected.join()} aria-label="Matching tickets" tabIndex={0}>
        {visible.map(([account, key, title, status]) => (
          <li key={key} data-account={account}>
            <strong>{title}</strong>
            <span>{key}</span>
            <b>{account}</b>
            <span>{status}</span>
          </li>
        ))}
      </ul>
    </div>
  );
}
