// Fails when a commit in base..head has a subject outside Conventional Commits,
// since next-version.mjs would silently skip it.
//
//   node scripts/check-commits.mjs <base> [head]   # default head: HEAD

import { execFileSync } from "node:child_process";

const [base, head = "HEAD"] = process.argv.slice(2);
if (!base) {
  console.error("usage: node scripts/check-commits.mjs <base> [head]");
  process.exit(2);
}

const types = ["feat", "fix", "perf", "docs", "chore", "test", "ci", "refactor", "build", "style", "revert"];
const subject = new RegExp(`^(${types.join("|")})(\\([^)]+\\))?!?: \\S`);

const log = execFileSync("git", ["log", "--no-merges", "--format=%h %s", `${base}..${head}`], {
  encoding: "utf8",
}).trim();
const bad = log.split("\n").filter(Boolean).filter((line) => !subject.test(line.slice(line.indexOf(" ") + 1)));

if (bad.length > 0) {
  console.error("These commit subjects are not Conventional Commits (see docs/releasing.md):");
  for (const line of bad) console.error(`  ${line}`);
  console.error(`Allowed types: ${types.join(", ")}`);
  process.exit(1);
}
