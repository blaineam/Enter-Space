#!/usr/bin/env node
// vm-profiles.mjs — create development provisioning profiles for the FSKit test variant that include
// every enabled Mac device on the account (so the QA VM too), and write them to a folder.
//
//   node vm-profiles.mjs <outDir>
//
// Why: the variant's FSKit module and app carry restricted entitlements (fskit.fsmodule, fskit.mount,
// app groups), which macOS only honours with a provisioning profile that lists the machine. Xcode's
// managed "Mac Team Provisioning Profile" is created and refreshed by Xcode itself and is not visible
// to the App Store Connect API, so it was never updated when the VM was registered. These are ordinary
// profiles made through the API, named "Soren QA VM <bundle id>", recreated on every run so the device
// list is always current. Uses rocket's ASC credentials (~/.rocket/config.json).
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

const outDir = process.argv[2];
if (!outDir) { console.error('usage: vm-profiles.mjs <outDir>'); process.exit(64); }

const BUNDLES = ['com.blainemiller.ReSpace.fskittest', 'com.blainemiller.ReSpace.fskittest.FSKit'];
const NAME = (id) => `Soren QA VM ${id}`;

const rocket = process.env.ROCKET_DIR || join(homedir(), 'Documents/mine/Personal/Apps/_shared/rocket');
const { makeToken, asc } = await import(pathToFileURL(join(rocket, 'lib/asc.mjs')).href);
const cfg = JSON.parse(await readFile(join(homedir(), '.rocket/config.json'), 'utf8'));
const api = asc(await makeToken({ keyPath: cfg.ascKeyPath, keyId: cfg.ascKeyId, issuerId: cfg.ascIssuerId }));

const devices = (await api.get('/v1/devices?filter[platform]=MAC_OS&filter[status]=ENABLED&limit=200')).data;
const certs = (await api.get('/v1/certificates?filter[certificateType]=DEVELOPMENT&limit=50')).data
  .filter((c) => new Date(c.attributes.expirationDate) > new Date());
if (!devices.length || !certs.length) { console.error('no enabled Mac devices or no development certificate'); process.exit(2); }

// Recreate: delete our earlier profiles so a newly registered device is picked up.
let url = '/v1/profiles?limit=200&fields[profiles]=name';
while (url) {
  const r = await api.get(url);
  for (const p of r.data) if (BUNDLES.some((b) => p.attributes.name === NAME(b))) await api.del(`/v1/profiles/${p.id}`);
  url = r.links?.next ? r.links.next.replace('https://api.appstoreconnect.apple.com', '') : null;
}

await mkdir(outDir, { recursive: true });
for (const id of BUNDLES) {
  const b = (await api.get(`/v1/bundleIds?filter[identifier]=${encodeURIComponent(id)}&limit=20`)).data.find((x) => x.attributes.identifier === id);
  if (!b) { console.error(`no App ID ${id} on the account`); process.exit(3); }
  const r = await api.post('/v1/profiles', { data: {
    type: 'profiles',
    attributes: { name: NAME(id), profileType: 'MAC_APP_DEVELOPMENT' },
    relationships: {
      bundleId: { data: { type: 'bundleIds', id: b.id } },
      certificates: { data: certs.map((c) => ({ type: 'certificates', id: c.id })) },
      devices: { data: devices.map((d) => ({ type: 'devices', id: d.id })) },
    },
  } });
  await writeFile(join(outDir, `${id}.provisionprofile`), Buffer.from(r.data.attributes.profileContent, 'base64'));
  console.log(`profile for ${id}: ${devices.length} devices, ${certs.length} cert(s)`);
}
