// Prints the highest CFBundleVersion already uploaded for Mosh Terminal and the next one.
// Reads ASC_KEY_PATH, ASC_KEY_ID, ASC_ISSUER_ID, APP_ID. Never prints the key.
import fs from "node:fs";
import crypto from "node:crypto";

const key = fs.readFileSync(process.env.ASC_KEY_PATH, "utf8");
const now = Math.floor(Date.now() / 1000);
const b64 = (o) => Buffer.from(JSON.stringify(o)).toString("base64url");
const head = b64({ alg: "ES256", kid: process.env.ASC_KEY_ID, typ: "JWT" });
const body = b64({ iss: process.env.ASC_ISSUER_ID, iat: now, exp: now + 900, aud: "appstoreconnect-v1" });
const sig = crypto.sign("sha256", Buffer.from(head + "." + body), { key, dsaEncoding: "ieee-p1363" }).toString("base64url");
const token = head + "." + body + "." + sig;
const appId = process.env.APP_ID || "6758943662";

const versions = [];
let url = "https://api.appstoreconnect.apple.com/v1/builds?filter[app]=" + appId + "&limit=200&fields[builds]=version";
while (url) {
  const r = await fetch(url, { headers: { Authorization: "Bearer " + token } });
  const text = await r.text();
  if (!r.ok) {
    console.error("builds query failed: HTTP " + r.status + " " + text.slice(0, 500));
    process.exit(1);
  }
  const j = JSON.parse(text);
  for (const b of j.data || []) {
    const n = parseInt(b.attributes?.version, 10);
    if (Number.isFinite(n)) versions.push(n);
  }
  url = j.links?.next || "";
}
const highest = versions.length ? Math.max(...versions) : 0;
console.log("highest=" + highest);
console.log("next=" + (highest + 1));
