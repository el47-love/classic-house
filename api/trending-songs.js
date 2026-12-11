import { adminClient, send } from './_lib/supabase.js';

export default async function handler(req, res) {
  if (req.method !== 'GET') {
    res.setHeader('Allow', 'GET');
    return send(res, 405, { error: 'Method not allowed' });
  }

  try {
    const db = adminClient();
    const since = new Date(Date.now() - 7 * 24 * 60 * 60 * 1000).toISOString();

    const { data, error } = await db
      .from('song_activity_events')
      .select('song_id,event_type')
      .gte('created_at', since)
      .limit(10000);

    if (error) return send(res, 500, { error: 'Could not load trending music' });

    const counts = {};

    for (const event of data || []) {
      if (!counts[event.song_id]) {
        counts[event.song_id] = {
          song_id: event.song_id,
          streams: 0,
          downloads: 0
        };
      }

      if (event.event_type === 'stream') counts[event.song_id].streams++;
      if (event.event_type === 'download') counts[event.song_id].downloads++;
    }

    const trending = Object.values(counts)
      .map(song => ({ ...song, score: song.streams + song.downloads }))
      .sort((a, b) => b.score - a.score);

    return send(res, 200, { trending, period_days: 7 });
  } catch (err) {
    console.error('Trending songs API error:', err?.message || err);
    return send(res, 500, { error: 'Server error' });
  }
}
