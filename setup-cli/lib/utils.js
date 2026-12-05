const os = require('os');

// Pinned default version of the rearm CLI installed when the caller
// does not override `version` (+ `digest`). Kept in code rather than as
// an action.yaml input default so the override rule can distinguish
// "not set" from "set to the default" — see setup() in ../index.js.
const DEFAULT_VERSION = '26.12.1';

// sha256 of each published install zip for DEFAULT_VERSION, keyed by the
// zip filename. Source: the sha256sums.txt published alongside the
// release. The download is verified against this in setup() before the
// CLI is extracted onto the runner. When a caller overrides `version`
// they must also pass the matching `digest` (both or neither — enforced
// in setup()), so this map only needs to cover the pinned default.
const DIGESTS = {
  'rearm-26.12.1-darwin-amd64.zip':  '859fac71bbececc359c15144e721187f84c36de0519ebb43d16e1e7abf2a95e3',
  'rearm-26.12.1-darwin-arm64.zip':  '872992d7780d296494abd448edfbd457468cd1a2475954c0ac6a8ac80d8fc9bf',
  'rearm-26.12.1-freebsd-386.zip':   '3fc0a77ef7f1aad5ae02142f4bd72db6ef23f06023f6f098406984ff6930c17f',
  'rearm-26.12.1-freebsd-amd64.zip': '665e02151835acf8183721892c4073d917977145cc5d02e5fd19801212f683ed',
  'rearm-26.12.1-freebsd-arm.zip':   'c5402758622a4a277e85dc9c9b978a153ed5161392b66934260c2fb0e3684d41',
  'rearm-26.12.1-linux-386.zip':     '1e427262a058aaccca0024e3485cdeff321af062d8a2f51d6d3c27589c360076',
  'rearm-26.12.1-linux-amd64.zip':   '943454b7924cafe4302d3f1257490c22cb434a1f9b881fb3ceb1956f573d9a37',
  'rearm-26.12.1-linux-arm.zip':     'ad0caabb51f3a3916e5f013b1e33a924a9daf69b837a94839d24b13fd14c114b',
  'rearm-26.12.1-linux-arm64.zip':   '5d07af31a6bfd4ac3eb31d64e53e472cd06dbe0e37a0e35f572e61f9971536fc',
  'rearm-26.12.1-openbsd-386.zip':   '6416775fb4257a5f41d1a7a8e749ada995f45bd105ffc3935c010775218dad5c',
  'rearm-26.12.1-openbsd-amd64.zip': '9b8460be9f92bc418e1f1ed2c87476079c9fe3a4264803630ba1ecaad54692f2',
  'rearm-26.12.1-solaris-amd64.zip': 'edb5fa6a48d0e00033df21b43d8bfa5951944d9f3817a0de5787407eb4bf5058',
  'rearm-26.12.1-windows-386.zip':   '0c0e3acb7cf6b361485c5c1fa45310a0e84dd50aed784eb8c9ffa7e51c957fed',
  'rearm-26.12.1-windows-amd64.zip': '4ad8cde44a8553b001f2f1bc5c51848f18bf1a38c869210b83f7ca9eb6d297ea',
};

// arch in [arm, x32, x64...] (https://nodejs.org/api/os.html#os_os_arch)
// return value in [amd64, 386, arm]
function mapArch(arch) {
  const mappings = {
    x32: '386',
    x64: 'amd64'
  };
  return mappings[arch] || arch;
}

// os in [darwin, linux, win32...] (https://nodejs.org/api/os.html#os_os_platform)
// return value in [darwin, linux, windows]
function mapOS(os) {
  const mappings = {
    win32: 'windows'
  };
  return mappings[os] || os;
}

function getDownloadObject(version) {
  const platform = os.platform();
  const filename = `rearm-${ version }-${ mapOS(platform) }-${ mapArch(os.arch()) }`;
  const extension = 'zip';
  const assetName = `${ filename }.${ extension }`;
  const binPath = filename;
  const url = `https://cdn.rearmhq.com/rearm-download/${ version }/${ assetName }`;
  return {
    url,
    binPath,
    assetName
  };
}

// Expected sha256 for one of DEFAULT_VERSION's published zips, by
// filename. Returns undefined when the runner's OS/arch isn't in the
// pinned set (setup() turns that into a clear failure).
function getExpectedDigest(assetName) {
  return DIGESTS[assetName];
}

module.exports = { getDownloadObject, getExpectedDigest, DEFAULT_VERSION };
