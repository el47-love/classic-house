import { adminClient, requireUser, send } from './_lib/supabase.js';

export default async function handler(req, res) {
  try {
    const db = adminClient();
    const auth = await requireUser(req, db);

    if (auth.error) {
      return send(res, auth.status, { error: auth.error });
    }

    const { data: profile, error: profileError } = await db
      .from('profiles')
      .select('id, role')
      .eq('id', auth.user.id)
      .maybeSingle();

    if (profileError || profile?.role !== 'admin') {
      return send(res, 403, { error: 'Admin access required' });
    }

    if (req.method === 'GET') {
      const { data: releases, error } = await db
        .from('albums')
        .select(`
          id,
          artist_id,
          title,
          description,
          cover_path,
          release_date,
          release_type,
          status,
          created_at,
          release_payments (
            id,
            amount,
            currency,
            payment_method,
            payment_number,
            transaction_reference,
            status,
            verified_by,
            verified_at,
            created_at
          ),
          album_tracks (
            id,
            song_id,
            track_number,
            songs (
              id,
              title,
              artist,
              genre,
              status,
              payment_status,
              review_status,
              removed_at
            )
          )
        `)
        .order('created_at', { ascending: false })
        .limit(100);

      if (error) {
        return send(res, 500, { error: error.message });
      }

      const artistIds = [...new Set((releases || []).map(r => r.artist_id).filter(Boolean))];
      let artistProfiles = [];

      if (artistIds.length) {
        const { data, error: profileError } = await db
          .from('profiles')
          .select('id, artist_name, artist_slug')
          .in('id', artistIds);

        if (profileError) {
          return send(res, 500, { error: profileError.message });
        }
        artistProfiles = data || [];
      }

      const profileById = new Map(artistProfiles.map(p => [p.id, p]));
      const enrichedReleases = (releases || []).map(release => ({
        ...release,
        artist_name: profileById.get(release.artist_id)?.artist_name || 'Unknown artist',
        artist_slug: profileById.get(release.artist_id)?.artist_slug || ''
      }));

      return send(res, 200, { releases: enrichedReleases });
    }

    if (req.method === 'PATCH') {
      const { action } = req.body || {};

      if (action === 'confirm_payment') {
        const { payment_id } = req.body || {};

        if (
          typeof payment_id !== 'string' ||
          !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(payment_id)
        ) {
          return send(res, 400, {
            error: 'A valid payment ID is required.'
          });
        }

        const { data, error } = await db.rpc(
          'confirm_release_payment',
          {
            p_payment_id: payment_id,
            p_admin_id: auth.user.id
          }
        );

        if (error) {
          const status = error.code === 'P0001' ? 409 : 500;

          return send(res, status, {
            error: error.message || 'Could not confirm release payment.'
          });
        }

        return send(res, 200, {
          message: 'Payment confirmed. Release moved to the review queue.',
          result: data
        });
      }

      if (action === 'review_release') {
        const { album_id, status: newStatus } = req.body || {};

        if (
          typeof album_id !== 'string' ||
          !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(album_id)
        ) {
          return send(res, 400, {
            error: 'A valid release ID is required.'
          });
        }

        if (!['published', 'changes_requested', 'rejected'].includes(newStatus)) {
          return send(res, 400, {
            error: 'Choose published, changes_requested, or rejected.'
          });
        }

        const { data, error } = await db.rpc(
          'review_album_release',
          {
            p_album_id: album_id,
            p_admin_id: auth.user.id,
            p_new_status: newStatus
          }
        );

        if (error) {
          const status = error.code === 'P0001' ? 409 : 500;

          return send(res, status, {
            error: error.message || 'Could not review release.'
          });
        }

        return send(res, 200, {
          message: newStatus === 'published'
            ? 'Release published successfully.'
            : newStatus === 'changes_requested'
              ? 'Changes requested. The artist can edit and resubmit without paying again.'
              : 'Release rejected.',
          result: data
        });
      }

      return send(res, 400, { error: 'Invalid admin action.' });
    }

    res.setHeader('Allow', 'GET, PATCH');
    return send(res, 405, { error: 'Method not allowed.' });

  } catch (error) {
    return send(res, 500, {
      error: error.message || 'Server error.'
    });
  }
}
