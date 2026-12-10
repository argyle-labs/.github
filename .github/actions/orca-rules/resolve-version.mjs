import { appendFileSync, existsSync, readFileSync } from "node:fs";

const MINIMUM_VERSION = "0.2.8-rc.3";
const TOOLKIT_SOURCE = "sparse+https://gitea.scottkey.me/api/packages/argyle-labs/cargo/";
const SEMVER = /^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$/;

function parse(version) {
  const match = SEMVER.exec(version);
  if (match === null) throw new Error(`not a semver version: ${version}`);
  return { core: match.slice(1, 4).map(Number), pre: match[4] === undefined ? [] : match[4].split(".") };
}

function comparePre(left, right) {
  if (left.length === 0 || right.length === 0) return right.length - left.length;
  for (let index = 0; index < Math.min(left.length, right.length); index += 1) {
    const [a, b] = [left[index], right[index]];
    const [numA, numB] = [/^\d+$/.test(a), /^\d+$/.test(b)];
    if (numA && numB && Number(a) !== Number(b)) return Number(a) - Number(b);
    if (numA !== numB) return numA ? -1 : 1;
    if (a !== b) return a < b ? -1 : 1;
  }
  return left.length - right.length;
}

function compare(left, right) {
  const [a, b] = [parse(left), parse(right)];
  for (let index = 0; index < 3; index += 1) if (a.core[index] !== b.core[index]) return a.core[index] - b.core[index];
  return comparePre(a.pre, b.pre);
}

function lockedToolkitVersions(path) {
  if (!existsSync(path)) return [];
  return readFileSync(path, "utf8")
    .split(/^\[\[package\]\]$/m)
    .filter((block) => /^name = "orca-plugin-toolkit"$/m.test(block))
    .map((block) => {
      const source = /^source = "([^"]+)"$/m.exec(block)?.[1] ?? "";
      if (source !== TOOLKIT_SOURCE) throw new Error(`orca-plugin-toolkit in Cargo.lock must come from ${TOOLKIT_SOURCE}, got: ${source || "none"}`);
      const version = /^version = "([^"]+)"$/m.exec(block)?.[1];
      if (version === undefined) throw new Error("orca-plugin-toolkit in Cargo.lock has no version");
      return version;
    });
}

const floor = process.env.ORCA_VERSION_FLOOR ?? "";
const candidates = [MINIMUM_VERSION, ...lockedToolkitVersions("Cargo.lock"), ...(floor === "" ? [] : [floor])];
candidates.forEach(parse);
const version = candidates.sort(compare).at(-1);
console.log(`orca rules version: ${version}`);
appendFileSync(process.env.GITHUB_OUTPUT, `version=${version}\n`);
