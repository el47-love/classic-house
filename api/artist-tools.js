import artistImage from '../lib/api-handlers/artist-image.js';
import artistProfile from '../lib/api-handlers/artist-profile.js';
import artists from '../lib/api-handlers/artists.js';

export default async function handler(req, res) {
  const handlers = { 'artist-image': artistImage, 'artist-profile': artistProfile, artists };
  const selected = handlers[req.query.handler];
  if (!selected) return res.status(404).json({ error: 'Unknown artist route' });
  return selected(req, res);
}
