/**
 * How the startup summary shows an OTLP endpoint: without userinfo, query or fragment, and
 * "unparseable" when anything is ambiguous, so a credential is never echoed. It reproduces Go's
 * sanitizeEndpoint, which formats with net/url's URL.String: only the scheme is lowercased and the
 * host and path are escaped. A WHATWG URL parser normalizes far more, so this is a hand port of Go
 * 1.26's url.Parse over UTF-8 bytes (conformance/vectors/endpoint-sanitize.json).
 */
import { utf8Encode } from "./utf8.ts";

const WITHHELD = "unparseable";

// Encoding modes, as in Go's net/url.
type Mode = "path" | "host" | "zone";

class ParseError extends Error {}

function fail(): never {
  throw new ParseError();
}

function isAlnum(c: number): boolean {
  return (c >= 0x61 && c <= 0x7a) || (c >= 0x41 && c <= 0x5a) || (c >= 0x30 && c <= 0x39);
}

// shouldEscape is Go's net/url shouldEscape for the modes this port needs.
function shouldEscape(c: number, mode: Mode): boolean {
  if (isAlnum(c)) return false;
  const ch = String.fromCharCode(c);
  if ("-_.~".includes(ch)) return false;
  return mode === "path" ? !"$&+,/:;=@".includes(ch) : !"!$&'()*+,;=:[]<>\"".includes(ch);
}

// A byte string holds one UTF-8 byte per char code, so Go's byte-wise logic ports directly.
type Bytes = string;

function toBytes(s: string): Bytes {
  let out = "";
  for (const b of utf8Encode(s)) out += String.fromCharCode(b);
  return out;
}

// urlUnescape is Go's unescape: it validates the escapes for mode and decodes them.
function urlUnescape(s: Bytes, mode: Mode): Bytes {
  return s.replace(/%([0-9a-f]{2})?|[^%]/gi, (ch, hex: string | undefined) => {
    if (ch.startsWith("%")) {
      if (hex === undefined) fail();
      const byte = Number.parseInt(hex, 16);
      if (mode === "host" && byte < 0x80 && byte !== 0x25) fail();
      if (mode === "zone" && byte !== 0x25 && byte !== 0x20 && shouldEscape(byte, "host")) fail();
      return String.fromCharCode(byte);
    }
    const byte = ch.charCodeAt(0);
    if (mode !== "path" && byte < 0x80 && shouldEscape(byte, mode)) fail();
    return ch;
  });
}

const UPPER_HEX = "0123456789ABCDEF";

function urlEscape(s: Bytes, mode: Mode): Bytes {
  let out = "";
  for (let i = 0; i < s.length; i++) {
    const c = s.charCodeAt(i);
    out += shouldEscape(c, mode) ? `%${UPPER_HEX[c >> 4]}${UPPER_HEX[c & 15]}` : s[i];
  }
  return out;
}

const RAW_PATH = /^[a-z0-9_.~!$&'()*+,:;=@%[\]/-]*$/i;

function validOptionalPort(port: Bytes): boolean {
  return port === "" || /^:[0-9]*$/.test(port);
}

const BAD_ESCAPE = /%(?![0-9a-f]{2})/i;
const USERINFO = /^[a-z0-9_.:~!$&'()*+,;=%-]*$/i;

// parseIPv4 is netip's strict dotted-decimal parse: four fields, no leading zeros, each <= 255.
function parseIPv4(s: string): boolean {
  const fields = s.split(".");
  return fields.length === 4 && fields.every((f) => /^(0|[1-9][0-9]{0,2})$/.test(f) && Number(f) <= 255);
}

// parseIPv6 is netip's IPv6 parse, with an optional non-empty zone after '%'.
function parseIPv6(input: string): boolean {
  let s = input;
  const pct = s.indexOf("%");
  if (pct !== -1) {
    if (pct === s.length - 1) return false;
    s = s.slice(0, pct);
  }
  let ellipsis = -1;
  let groups = 0;
  if (s.startsWith("::")) {
    ellipsis = 0;
    s = s.slice(2);
    if (s === "") return true;
  }
  while (groups < 8) {
    const m = /^[0-9a-fA-F]*/.exec(s)?.[0] ?? "";
    if (m.length === 0 || m.length > 4) return false;
    if (s[m.length] === ".") {
      if ((ellipsis < 0 && groups !== 6) || groups + 2 > 8) return false;
      if (!parseIPv4(s)) return false;
      groups += 2;
      s = "";
      break;
    }
    groups++;
    s = s.slice(m.length);
    if (s === "") break;
    if (s[0] !== ":" || s.length === 1) return false;
    s = s.slice(1);
    if (s[0] === ":") {
      if (ellipsis >= 0) return false;
      ellipsis = groups;
      s = s.slice(1);
      if (s === "") break;
    }
  }
  if (s !== "") return false;
  if (groups < 8) return ellipsis >= 0;
  return ellipsis < 0;
}

// isIPv6Literal reports whether netip.ParseAddr accepts s as an address that is not IPv4.
function isIPv6Literal(s: string): boolean {
  const first = /[.:%]/.exec(s)?.[0];
  return first === ":" && parseIPv6(s);
}

function parseHost(scheme: string, host: Bytes): Bytes {
  const open = host.lastIndexOf("[");
  if (open > 0) fail();
  if (open === 0) {
    const close = host.lastIndexOf("]");
    if (close < 0) fail();
    const colonPort = host.slice(close + 1);
    if (!validOptionalPort(colonPort)) fail();
    const port = urlUnescape(colonPort, "host");
    const hostname = host.slice(1, close);
    const zone = hostname.indexOf("%25");
    const unescaped =
      zone >= 0
        ? urlUnescape(hostname.slice(0, zone), "host") + urlUnescape(hostname.slice(zone), "zone")
        : urlUnescape(hostname, "host");
    if (!isIPv6Literal(unescaped)) fail();
    return `[${unescaped}]${port}`;
  }
  let i = host.indexOf(":");
  if (i !== -1) {
    const last = host.lastIndexOf(":");
    // Go 1.26 keeps the first colon for http and https (GODEBUG urlstrictcolons=1).
    if (last !== i && scheme !== "http" && scheme !== "https") i = last;
    if (!validOptionalPort(host.slice(i))) fail();
  }
  return urlUnescape(host, "host");
}

/** Renders an exporter endpoint for display without credentials, as Go's sanitizeEndpoint does. */
export function sanitizeEndpoint(raw: string): string {
  const schemeless = !raw.includes("://");
  const input = toBytes(schemeless ? `//${raw}` : raw);
  const hash = input.indexOf("#");
  const url = hash < 0 ? input : input.slice(0, hash);
  for (let i = 0; i < url.length; i++) {
    const byte = url.charCodeAt(i);
    if (byte < 0x20 || byte === 0x7f) return WITHHELD;
  }
  if (hash >= 0 && BAD_ESCAPE.test(input.slice(hash + 1))) return WITHHELD;

  // Only authority-bearing URLs can produce a summary. Query and fragment are never printed.
  const pathAndAuthority = url.split("?", 1)[0] ?? "";
  const parts = /^([a-z][a-z0-9+.-]*:)?\/\/([^/]+)(.*)$/i.exec(pathAndAuthority);
  if (parts === null) return WITHHELD;
  const [, scheme = "", authority = "", path = ""] = parts;
  const at = authority.indexOf("@");
  const firstAt = input.indexOf("@");
  if (firstAt !== input.lastIndexOf("@") || (firstAt >= 0 && at < 0)) return WITHHELD;
  if (at >= 0) {
    const userinfo = authority.slice(0, at);
    if (!USERINFO.test(userinfo) || BAD_ESCAPE.test(userinfo)) return WITHHELD;
  }

  try {
    const prefix = scheme.toLowerCase();
    const host = parseHost(prefix.slice(0, -1), authority.slice(at + 1));
    if (host === "") return WITHHELD;
    const decoded = urlUnescape(path, "path");
    const escaped = RAW_PATH.test(path) ? path : urlEscape(decoded, "path");
    if (escaped.includes("@")) return WITHHELD;
    return `${schemeless ? "" : `${prefix}//`}${urlEscape(host, "host")}${escaped}`;
  } catch (err) {
    if (err instanceof ParseError) return WITHHELD;
    throw err;
  }
}
