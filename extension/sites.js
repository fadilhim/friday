// @ts-check

/**
 * Which sites one request may touch. The server sends `rules` only with --allow-all-sites or
 * --block-site, and leaves `sites` empty then, so an extension without these rules denies all.
 *
 * @typedef {{allSites: boolean, sites: string[], blocked: (string | null)[]}} SiteRules
 */

export const BLOCKED = "blocked by --block-site";
export const DISALLOWED = "not in --allow-site";

/** The URL parser's host name, without trailing dots. */
const hostOf = (/** @type {string} */ url) => new URL(url).hostname.replace(/\.+$/, "");

/**
 * The rules of a request. Blocked hosts go through the same parser as page URLs; one it cannot
 * read becomes null, which blocks everything.
 *
 * @param {{sites: string[], rules?: {allSites: boolean, sites: string[], blocked: string[]}}} request
 * @returns {SiteRules}
 */
export function siteRules({ sites, rules }) {
  if (!rules) return { allSites: false, sites, blocked: [] };
  const blocked = rules.blocked.map((host) =>
    URL.canParse(`http://${host}`) ? hostOf(`http://${host}`) : null,
  );
  return { ...rules, blocked };
}

/**
 * Why a URL is off limits, or undefined when it may be used. A block covers the host and its
 * subdomains on any scheme and port, and wins over every allow rule.
 *
 * @param {string | undefined} url
 * @param {SiteRules} rules
 */
export function siteDenial(url, { allSites, sites, blocked }) {
  if (!url || !URL.canParse(url)) return DISALLOWED;
  const host = hostOf(url);
  if (blocked.some((name) => name === null || host === name || host.endsWith(`.${name}`))) {
    return BLOCKED;
  }
  if (!/^https?:/i.test(url)) return DISALLOWED;
  return allSites || sites.includes(new URL(url).origin) ? undefined : DISALLOWED;
}
