// Engine check of the sbom-sign-scan crypto run: one SHA-256 call through node:crypto.
import { createHash } from 'node:crypto';

export function digest(text: string): string {
  return createHash('sha256').update(text).digest('hex');
}

console.log(digest('engine check').length);
