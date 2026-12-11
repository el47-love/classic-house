import songPage from '../lib/api-handlers/seo-song-page.js';
import artistPage from '../lib/api-handlers/seo-artist-page.js';
import sitemap from '../lib/api-handlers/seo-sitemap.js';

export default async function handler(req, res) {
  const handlers = { 'song-page': songPage, 'artist-page': artistPage, sitemap };
  const selected = handlers[req.query.handler];
  if (!selected) return res.status(404).json({ error: 'Unknown SEO route' });
  return selected(req, res);
}
